## Versioned project manifest and deterministic test discovery adapters.
import std/[os, json, strutils, strtabs, tables, sets, algorithm, sequtils]
import posix
import ./common
import ./environment

const PytestBridge = staticRead("adapters/omnitest_pytest.py")

proc fail(message: string) {.noreturn.} =
  raise newException(OmniError, "Invalid manifest: " & message)

proc objectField(node: JsonNode, key: string, default = false): JsonNode =
  if not node.hasKey(key):
    if default: return newJObject()
    fail("missing " & key)
  result = node[key]
  if result.kind != JObject: fail(key & " must be an object")

proc allowed(node: JsonNode, names: openArray[string], context: string) =
  for key, value in node:
    if key notin names: fail("unknown " & context & " field: " & key)

proc stringField(node: JsonNode, key: string, fallback = ""): string =
  if not node.hasKey(key): return fallback
  if node[key].kind != JString: fail(key & " must be a string")
  result = node[key].getStr
  if '\0' in result: fail(key & " contains a NUL character")

proc integerField(node: JsonNode, key: string, fallback, minimum, maximum: int): int =
  if not node.hasKey(key): return fallback
  if node[key].kind != JInt: fail(key & " must be an integer")
  let value = node[key].getBiggestInt
  if value < minimum.BiggestInt or value > maximum.BiggestInt:
    fail(key & " is outside its supported range")
  int(value)

proc boolField(node: JsonNode, key: string, fallback: bool): bool =
  if not node.hasKey(key): return fallback
  if node[key].kind != JBool: fail(key & " must be a boolean")
  node[key].getBool

proc stringArray(node: JsonNode, key: string, fallback: seq[string] = @[]): seq[string] =
  if not node.hasKey(key): return fallback
  if node[key].kind != JArray: fail(key & " must be an array")
  for item in node[key]:
    if item.kind != JString or '\0' in item.getStr:
      fail(key & " must contain strings without NUL characters")
    result.add(item.getStr)

proc checkRelative(path: string, context: string, allowDot = true) =
  if path.len == 0 or isAbsolute(path) or '\\' in path:
    fail(context & " must be a nonempty relative path")
  if path == "." and not allowDot: fail(context & " cannot be the whole repository")
  for component in path.split('/'):
    if component == ".." or component == ".git":
      fail(context & " cannot traverse parents or Git metadata")

proc normalizeEnvironment(node: JsonNode): JsonNode =
  allowed(node, ["profile", "required", "inherit", "values", "map"], "environment")
  let profile = stringField(node, "profile")
  if profile.len > 0 and not validName(profile): fail("invalid profile name")
  let required = stringArray(node, "required")
  let inherited = stringArray(node, "inherit")
  for name in required & inherited:
    if not validEnvName(name): fail("invalid environment variable name")
  let values = objectField(node, "values", true)
  let mapping = objectField(node, "map", true)
  for name, value in values:
    if not validEnvName(name) or value.kind != JString or '\0' in value.getStr:
      fail("environment values must map variable names to strings")
  for target, source in mapping:
    if not validEnvName(target) or source.kind != JString or not validEnvName(source.getStr):
      fail("environment map must map target variable names to source variable names")
  %*{"profile": profile, "required": required, "inherit": inherited,
     "values": values, "map": mapping}

proc normalizeUnit(node: JsonNode, kind: string, defaultDeps: seq[string]): JsonNode =
  if node.kind != JObject: fail(kind & " entries must be objects")
  allowed(node, ["id", "argv", "cwd", "depends_on", "timeout_seconds", "max_attempts",
    "replayable", "optional", "cache_inputs", "cache_outputs", "description"], "unit")
  let id = stringField(node, "id")
  if not validName(id): fail("unit id must use letters, digits, dot, underscore or dash")
  let argv = stringArray(node, "argv")
  if argv.len == 0 or argv[0].len == 0: fail("unit " & id & " needs a command argv")
  let cwd = stringField(node, "cwd", ".")
  checkRelative(cwd, "cwd")
  let inputs = stringArray(node, "cache_inputs")
  let outputs = stringArray(node, "cache_outputs")
  if kind != "prepare" and inputs.len > 0: fail("cache_inputs is only supported for prepare units")
  if kind != "prepare" and outputs.len > 0: fail("cache_outputs is only supported for prepare units")
  for path in inputs: checkRelative(path, "cache_inputs", false)
  for path in outputs:
    checkRelative(path, "cache_outputs", false)
    if path.anyIt(it in {'*', '?', '[', ']'}): fail("cache_outputs must contain exact paths")
  result = %*{"id": id, "argv": argv, "cwd": cwd,
    "depends_on": stringArray(node, "depends_on", defaultDeps),
    "timeout_seconds": integerField(node, "timeout_seconds", 300, 1, 604800),
    "max_attempts": integerField(node, "max_attempts", 1, 1, 20),
    "replayable": boolField(node, "replayable", true),
    "optional": boolField(node, "optional", false),
    "description": stringField(node, "description"),
    "kind": kind, "status": "pending", "attempts": [], "cache_inputs": inputs,
    "cache_outputs": outputs}

proc normalizeSuite(node: JsonNode, defaultDeps: seq[string]): JsonNode =
  if node.kind != JObject: fail("suite entries must be objects")
  allowed(node, ["id", "adapter", "paths", "argv", "cwd", "depends_on", "timeout_seconds",
    "max_attempts", "replayable", "optional", "granularity", "compiler", "flags",
    "description", "collection_timeout_seconds"], "suite")
  let id = stringField(node, "id")
  if not validName(id): fail("invalid suite id")
  let adapter = stringField(node, "adapter")
  if adapter notin ["nim", "pytest"]: fail("suite adapter must be nim or pytest")
  let cwd = stringField(node, "cwd", ".")
  checkRelative(cwd, "suite cwd")
  let paths = stringArray(node, "paths", @["tests"])
  if paths.len == 0: fail("suite paths must not be empty")
  for path in paths: checkRelative(path, "suite path")
  let granularity = stringField(node, "granularity", if adapter == "nim": "file" else: "case")
  if granularity notin ["file", "case"] or (adapter == "nim" and granularity != "file"):
    fail("unsupported suite granularity")
  let argv = stringArray(node, "argv", @["python3", "-m", "pytest"])
  if argv.len == 0 or argv[0].len == 0: fail("suite argv must contain a command")
  let compiler = stringField(node, "compiler", "nim")
  if compiler.len == 0: fail("Nim compiler must not be empty")
  result = %*{"id": id, "adapter": adapter, "cwd": cwd, "paths": paths, "argv": argv,
    "depends_on": stringArray(node, "depends_on", defaultDeps), "granularity": granularity,
    "timeout_seconds": integerField(node, "timeout_seconds", 300, 1, 604800),
    "collection_timeout_seconds": integerField(node, "collection_timeout_seconds", 120, 1, 3600),
    "max_attempts": integerField(node, "max_attempts", 1, 1, 20),
    "replayable": boolField(node, "replayable", true), "optional": boolField(node, "optional", false),
    "compiler": compiler, "flags": stringArray(node, "flags"),
    "description": stringField(node, "description")}

proc normalizeNativeCampaign(node: JsonNode): JsonNode =
  if node.kind != JObject: fail("campaign entries must be objects")
  allowed(node, ["id", "request_id", "driver", "adapter", "protocol", "backend",
    "parameters", "bindings", "recovery", "publication", "adapter_argv"], "campaign")
  let id = stringField(node, "id")
  let requestId = stringField(node, "request_id")
  if not validName(id): fail("campaign id must identify a campaign")
  if not validName(requestId): fail("campaign request_id must identify a stable request")
  if stringField(node, "driver") != "native_campaign":
    fail("campaign driver must be native_campaign")
  let adapter = stringField(node, "adapter")
  if not validName(adapter): fail("campaign adapter must identify an adapter")
  if stringField(node, "protocol") != "omnitest-native-campaign/1":
    fail("unsupported native campaign protocol")
  if stringField(node, "backend") != "tmux":
    fail("native campaign backend must be tmux")
  let recovery = stringField(node, "recovery")
  if recovery notin ["native", "none"]: fail("campaign recovery must be native or none")
  let publication = stringField(node, "publication")
  if publication notin ["native_with_central_index", "central_only", "disabled"]:
    fail("unsupported native campaign publication mode")
  let parameters = objectField(node, "parameters")
  let bindings = objectField(node, "bindings")
  allowed(bindings, ["financial_parent", "offline_evidence", "credentials", "authorization",
    "budget_allowance"], "campaign bindings")
  for role, reference in bindings:
    if reference.kind != JString or not validName(reference.getStr):
      fail("campaign bindings must contain local reference identifiers")
  let argv = stringArray(node, "adapter_argv", if adapter == "nimagent":
    @["python3", "scripts/qa/omnitest_native.py"] else: @[])
  if argv.len == 0 or argv[0].len == 0:
    fail("campaign adapter_argv must specify an executable for this adapter")
  # Native operations and recovery are separate from argv test units. Their
  # capabilities and recognized parameters are verified by the protocol peer.
  %*{"id": id, "request_id": requestId, "driver": "native_campaign", "adapter": adapter,
    "protocol": "omnitest-native-campaign/1", "backend": "tmux", "parameters": parameters,
    "bindings": bindings, "recovery": recovery, "publication": publication, "adapter_argv": argv}

proc validateManifest*(value: JsonNode): JsonNode =
  if value == nil or value.kind != JObject: fail("root must be an object")
  if not value.hasKey("schema_version") or value["schema_version"].kind != JInt or
      value["schema_version"].getBiggestInt notin [1.BiggestInt, 2.BiggestInt]:
    fail("schema_version must be 1 or 2")
  let version = value["schema_version"].getInt
  var rootFields = @["schema_version", "name", "description", "environment", "prepare", "tests",
    "suites", "cleanup", "publication", "workspace", "toolchains", "source"]
  if version == 2: rootFields.add @["default_campaign", "campaigns"]
  allowed(value, rootFields, "root")
  let name = stringField(value, "name")
  if not validName(name): fail("name must identify the project")
  result = %*{"schema_version": version, "name": name,
    "description": stringField(value, "description"),
    "environment": normalizeEnvironment(objectField(value, "environment", true)),
    "prepare": [], "tests": [], "suites": []}
  var ids = initHashSet[string]()
  var prepareIds: seq[string]
  for key in ["prepare", "tests", "suites"]:
    if value.hasKey(key) and value[key].kind != JArray: fail(key & " must be an array")
  if value.hasKey("prepare"):
    for unit in value["prepare"]:
      let normalized = normalizeUnit(unit, "prepare", @[])
      let id = normalized["id"].getStr
      if id in ids: fail("duplicate id: " & id)
      ids.incl(id)
      prepareIds.add(id)
      result["prepare"].add(normalized)
  for key in ["tests", "suites"]:
    if value.hasKey(key):
      for node in value[key]:
        let normalized = if key == "tests": normalizeUnit(node, "test", prepareIds)
                         else: normalizeSuite(node, prepareIds)
        let id = normalized["id"].getStr
        if id in ids: fail("duplicate id: " & id)
        ids.incl(id)
        result[key].add(normalized)
  if version == 2:
    if value.hasKey("campaigns") and value["campaigns"].kind != JArray:
      fail("campaigns must be an array")
    result["campaigns"] = newJArray()
    var campaignIds = initHashSet[string]()
    var requestIds = initHashSet[string]()
    if value.hasKey("campaigns"):
      for campaign in value["campaigns"]:
        let normalized = normalizeNativeCampaign(campaign)
        let id = normalized["id"].getStr
        let requestId = normalized["request_id"].getStr
        if id in campaignIds: fail("duplicate campaign id")
        if requestId in requestIds: fail("duplicate campaign request_id")
        campaignIds.incl(id)
        requestIds.incl(requestId)
        result["campaigns"].add(normalized)
    let defaultCampaign = stringField(value, "default_campaign")
    if result["campaigns"].len > 0 and defaultCampaign notin campaignIds:
      fail("default_campaign must identify a declared campaign")
    if result["campaigns"].len == 0 and defaultCampaign.len > 0:
      fail("default_campaign requires a declared campaign")
    result["default_campaign"] = %defaultCampaign
  if result["tests"].len == 0 and result["suites"].len == 0 and
      (version == 1 or result["campaigns"].len == 0):
    fail("at least one test or suite is required")
  var graph = initTable[string, seq[string]]()
  for key in ["prepare", "tests", "suites"]:
    for unit in result[key]:
      let id = unit["id"].getStr
      let deps = strings(unit["depends_on"])
      for dependency in deps:
        if dependency notin ids: fail("unknown dependency " & dependency & " for " & id)
        if key == "prepare" and dependency notin prepareIds:
          fail("prepare dependencies must refer to other prepare units")
      graph[id] = deps
  var visiting, visited: HashSet[string]
  visiting = initHashSet[string]()
  visited = initHashSet[string]()
  proc visit(id: string) =
    if id in visiting: fail("cyclic dependency at " & id)
    if id in visited: return
    visiting.incl(id)
    for dependency in graph[id]: visit(dependency)
    visiting.excl(id)
    visited.incl(id)
  for id in ids: visit(id)
  let cleanup = objectField(value, "cleanup", true)
  allowed(cleanup, ["paths"], "cleanup")
  let paths = stringArray(cleanup, "paths")
  for path in paths:
    checkRelative(path, "cleanup path", false)
    if path == ".omnitest.json": fail("cleanup cannot delete the manifest")
    if path.anyIt(it in {'*', '?', '[', ']'}): fail("cleanup paths must be exact paths, not glob patterns")
  result["cleanup"] = %*{"paths": paths}
  let workspace = objectField(value, "workspace", true)
  allowed(workspace, ["ignore_paths"], "workspace")
  let ignored = stringArray(workspace, "ignore_paths")
  for path in ignored: checkRelative(path, "workspace ignore path", false)
  result["workspace"] = %*{"ignore_paths": ignored}
  let publication = objectField(value, "publication", true)
  allowed(publication, ["enabled"], "publication")
  result["publication"] = %*{"enabled": boolField(publication, "enabled", true)}
  let source = objectField(value, "source", true)
  allowed(source, ["branch"], "source")
  result["source"] = %*{"branch": stringField(source, "branch")}
  let toolchains = objectField(value, "toolchains", true)
  for tool, constraint in toolchains:
    if not validName(tool): fail("invalid toolchain name")
    if constraint.kind == JString:
      if constraint.getStr.len == 0: fail("toolchain version must not be empty")
    elif constraint.kind == JObject:
      allowed(constraint, ["argv", "version"], "toolchain")
      let command = stringArray(constraint, "argv")
      if command.len == 0 or command[0].len == 0: fail("toolchain argv must not be empty")
      if stringField(constraint, "version").len == 0: fail("toolchain version is required")
    else: fail("toolchain must be a version string or an argv/version object")
  result["toolchains"] = toolchains

proc isNativeManifest*(manifest: JsonNode): bool =
  manifest != nil and manifest.kind == JObject and
    getInt(manifest, "schema_version") == 2 and manifest.hasKey("campaigns") and
    manifest["campaigns"].kind == JArray and manifest["campaigns"].len > 0

proc selectedNativeCampaign*(manifest: JsonNode, selector = ""): JsonNode =
  if not isNativeManifest(manifest):
    raise newException(OmniError, "This project has no native campaign manifest")
  let selected = if selector.len > 0: selector else: common.getStr(manifest, "default_campaign")
  for campaign in manifest["campaigns"]:
    if common.getStr(campaign, "id") == selected: return campaign.copy()
  raise newException(OmniError, "Native campaign selection is missing or unknown; choose a declared campaign")

proc loadManifest*(path: string): JsonNode =
  # A nonblocking open plus fstat on that same descriptor rejects pipes,
  # devices and directories without a check/open race or a blocking read.
  let descriptor = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK)
  if descriptor < 0:
    raise newException(OmniError, "Cannot read project manifest JSON: " & path)
  defer: discard posix.close(descriptor)
  var information: Stat
  if posix.fstat(descriptor, information) != 0 or not S_ISREG(information.st_mode):
    raise newException(OmniError, "Project manifest must be a readable regular file: " & path)
  var content = ""
  var buffer: array[8192, char]
  while true:
    let count = posix.read(descriptor, addr buffer[0], buffer.len)
    if count < 0:
      if errno == EINTR: continue
      raise newException(OmniError, "Cannot read project manifest JSON: " & path)
    if count == 0: break
    let offset = content.len
    content.setLen(offset + count)
    copyMem(addr content[offset], addr buffer[0], count)
  var value: JsonNode
  try: value = parseJson(content)
  except CatchableError:
    raise newException(OmniError, "Cannot read project manifest JSON: " & path)
  validateManifest(value)

proc initialUnits*(manifest: JsonNode): seq[JsonNode] =
  for key in ["prepare", "tests"]:
    for unit in manifest[key]: result.add(parseJson($unit))

proc globMatches(path, pattern: string): bool =
  var memo = initTable[(int, int), bool]()
  proc match(i, j: int): bool =
    let key = (i, j)
    if memo.hasKey(key): return memo[key]
    if j == pattern.len: result = i == path.len
    elif pattern[j] == '*':
      let recursive = j + 1 < pattern.len and pattern[j + 1] == '*'
      let next = j + (if recursive: 2 else: 1)
      result = match(i, next)
      if not result and recursive and next < pattern.len and pattern[next] == '/':
        result = match(i, next + 1)
      if not result and i < path.len and (recursive or path[i] != '/'):
        result = match(i + 1, j)
    elif i < path.len and (pattern[j] == path[i] or (pattern[j] == '?' and path[i] != '/')):
      result = match(i + 1, j + 1)
    memo[key] = result
  match(0, 0)

proc suiteFiles(base: string, patterns: seq[string]): seq[string] =
  var found = initHashSet[string]()
  for pattern in patterns:
    let literal = base / pattern
    if fileExists(literal):
      discard safePath(base, pattern)
      if literal.endsWith(".nim"): found.incl(pattern)
      continue
    if dirExists(literal):
      discard safePath(base, pattern)
      for file in walkDirRec(literal):
        if file.endsWith(".nim") and not symlinkExists(file):
          found.incl(relativePath(file, base))
      continue
    for file in walkDirRec(base, relative = true):
      if file.endsWith(".nim") and globMatches(file, pattern):
        discard safePath(base, file)
        found.incl(file)
  for path in found: result.add(path)
  result.sort()

proc suiteUnit(suite: JsonNode, selector: string, argv: seq[string]): JsonNode =
  let id = suite["id"].getStr & "--" & digest(selector)[0 .. 15]
  %*{"id": id, "suite_id": suite["id"], "selector": selector,
    "adapter": suite["adapter"], "argv": argv, "cwd": suite["cwd"],
    "depends_on": suite["depends_on"], "timeout_seconds": suite["timeout_seconds"],
    "max_attempts": suite["max_attempts"], "replayable": suite["replayable"],
    "optional": suite["optional"], "kind": "test", "status": "pending", "attempts": []}

proc expandSuite*(suite: JsonNode, projectPath: string, env: StringTableRef,
                  runDir: string): seq[JsonNode] =
  let cwd = safePath(projectPath, suite["cwd"].getStr)
  let suiteId = suite["id"].getStr
  let suiteDir = runDir / "suites" / suiteId
  createDir(suiteDir)
  setFilePermissions(suiteDir, {fpUserRead, fpUserWrite, fpUserExec})
  if suite["adapter"].getStr == "nim":
    let files = suiteFiles(cwd, strings(suite["paths"]))
    if files.len == 0: raise newException(OmniError, "Nim suite " & suiteId & " contains no matching files")
    for path in files:
      let unitDir = suiteDir / digest(path)[0 .. 15]
      createDir(unitDir)
      var command = @[suite["compiler"].getStr, "c", "-r"]
      command.add(strings(suite["flags"]))
      command.add(@["--nimcache:" & unitDir / "nimcache", "--out:" & unitDir / "test", path])
      result.add(suiteUnit(suite, path, command))
  else:
    let bridgeDir = suiteDir / "adapter"
    createDir(bridgeDir)
    writeFile(bridgeDir / "omnitest_pytest.py", PytestBridge)
    let collectPath = suiteDir / "collection.json"
    if fileExists(collectPath): removeFile(collectPath)
    var childEnv = newStringTable(modeCaseSensitive)
    for key, value in env: childEnv[key] = value
    childEnv["PYTHONDONTWRITEBYTECODE"] = "1"
    childEnv["PYTHONPATH"] = bridgeDir & (if childEnv.hasKey("PYTHONPATH") and childEnv["PYTHONPATH"].len > 0:
        ":" & childEnv["PYTHONPATH"] else: "")
    childEnv["OMNITEST_COLLECT_FILE"] = collectPath
    let cacheOption = "cache_dir=" & suiteDir / "pytest-cache"
    var command = strings(suite["argv"])
    command.add(@["--collect-only", "-q", "-p", "omnitest_pytest", "-o", cacheOption])
    command.add(strings(suite["paths"]))
    let collected = runCmd(command, cwd, childEnv, suite["collection_timeout_seconds"].getInt)
    var concealed: seq[string]
    for key, value in childEnv:
      if value.len > 0: concealed.add(value)
    writeFile(suiteDir / "collection.log", redact(collected.output, concealed))
    if collected.code != 0:
      raise newException(OmniError, "Pytest collection failed for " & suiteId & " (exit " & $collected.code & ")")
    if not fileExists(collectPath):
      raise newException(OmniError, "Pytest collection did not produce its structured manifest")
    let collection = readJson(collectPath)
    if collection.kind != JObject or not collection.hasKey("nodeids") or collection["nodeids"].kind != JArray:
      raise newException(OmniError, "Invalid pytest collection result")
    var seen = initHashSet[string]()
    let collectionRoot = common.getStr(collection, "rootpath", cwd)
    for item in collection["nodeids"]:
      if item.kind != JString: raise newException(OmniError, "Invalid pytest node identifier")
      let nodeid = item.getStr
      let selector = if suite["granularity"].getStr == "file": nodeid.split("::")[0] else: nodeid
      if selector.len == 0 or '\0' in selector: raise newException(OmniError, "Invalid pytest selector")
      if selector in seen: continue
      seen.incl(selector)
      let separator = selector.find("::")
      let filePart = if separator < 0: selector else: selector[0 ..< separator]
      let suffix = if separator < 0: "" else: selector[separator .. ^1]
      let absoluteFile = absolutePath(filePart, collectionRoot)
      discard safePath(projectPath, relativePath(absoluteFile, projectPath))
      var execute = strings(suite["argv"])
      execute.add(@["-o", cacheOption, absoluteFile & suffix])
      result.add(suiteUnit(suite, selector, execute))
    if result.len == 0: raise newException(OmniError, "Pytest suite " & suiteId & " collected no tests")

proc defaultManifest*(projectPath, name: string): JsonNode =
  result = %*{"schema_version": 1, "name": name,
    "environment": {"required": [], "map": {}, "values": {}},
    "prepare": [], "tests": [], "suites": [],
    "workspace": {"ignore_paths": []}, "cleanup": {"paths": []},
    "publication": {"enabled": true}}
  var hasNimble = false
  for path in walkFiles(projectPath / "*.nimble"): hasNimble = true
  if hasNimble:
    result["prepare"].add(%*{"id": "nim-dependencies", "argv": @["nimble", "install", "--depsOnly", "-y"],
      "timeout_seconds": 900})
    result["tests"].add(%*{"id": "nim-tests", "argv": @["nimble", "test", "-y"],
      "depends_on": @["nim-dependencies"]})
  elif dirExists(projectPath / "tests"):
    var hasNimTests = false
    for path in walkDirRec(projectPath / "tests"):
      if path.endsWith(".nim"): hasNimTests = true
    if hasNimTests:
      var flags: seq[string]
      if dirExists(projectPath / "src"): flags.add("--path:src")
      result["suites"].add(%*{"id": "nim-tests", "adapter": "nim", "paths": @["tests/**/*.nim"], "flags": flags})
  var pythonProject = fileExists(projectPath / "pyproject.toml") or fileExists(projectPath / "requirements.txt") or
    fileExists(projectPath / "pytest.ini") or fileExists(projectPath / "setup.py")
  if not pythonProject and dirExists(projectPath / "tests"):
    for path in walkDirRec(projectPath / "tests"):
      if path.endsWith(".py"): pythonProject = true
  if pythonProject:
    var prefix = @["python3", "-m", "pytest"]
    var dependencies: seq[string]
    if fileExists(projectPath / "uv.lock"):
      result["prepare"].add(%*{"id": "python-dependencies", "argv": @["uv", "sync", "--locked"],
        "cache_inputs": @["pyproject.toml", "uv.lock"], "cache_outputs": @[".venv/pyvenv.cfg"],
        "timeout_seconds": 900})
      prefix = @["uv", "run", "--locked", "pytest"]
      dependencies.add("python-dependencies")
      result["workspace"]["ignore_paths"].add(%".venv")
    result["suites"].add(%*{"id": "python-tests", "adapter": "pytest", "argv": prefix,
      "paths": @[if dirExists(projectPath / "tests"): "tests" else: "."], "depends_on": dependencies})
  if result["tests"].len == 0 and result["suites"].len == 0:
    raise newException(OmniError, "No supported test entry point detected; create .omnitest.json with explicit tests")
  # Return a user-editable source manifest rather than serialized runtime state.
  discard validateManifest(result)

proc firstVersion(text: string): string =
  for token in text.splitWhitespace:
    let candidate = token.strip(chars = {'v', ',', ';', '(', ')'})
    if candidate.len > 0 and candidate[0].isDigit and '.' in candidate and
        candidate.allIt(it.isDigit or it == '.'):
      return candidate

proc checkToolchains*(projectPath: string, manifest: JsonNode, env: StringTableRef): JsonNode =
  result = %*{"ok": true, "checks": []}
  if not manifest.hasKey("toolchains"): return
  for name, constraint in manifest["toolchains"]:
    var command: seq[string]
    var expected: string
    if constraint.kind == JString:
      expected = constraint.getStr
      command = @[if name == "python": "python3" else: name, "--version"]
    else:
      expected = constraint["version"].getStr
      command = strings(constraint["argv"])
    var actual = ""
    var code = -1
    try:
      let invoked = runCmd(command, projectPath, env, 15)
      actual = firstVersion(invoked.output)
      code = invoked.code
    except CatchableError: discard
    let ok = code == 0 and (actual == expected or actual.startsWith(expected & "."))
    if not ok: result["ok"] = %false
    result["checks"].add(%*{"tool": name, "expected": expected, "actual": actual,
      "ok": ok, "status": if code != 0: "unavailable" elif not ok: "version_mismatch" else: "ready"})
