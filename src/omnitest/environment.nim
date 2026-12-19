## Local per-project environment profiles. Secrets are never part of a manifest.
import std/[os, json, strtabs, strutils, sequtils, algorithm, times]
import ./common, ./yek, ./cardkeys

const BaseInherited = ["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR"]

type EnvironmentSnapshot* = object
  env*: StringTableRef
  secrets*: seq[string]

proc validName*(name: string): bool =
  if name.len == 0 or name in [".", ".."]: return false
  for ch in name:
    if not (ch.isAlphaNumeric or ch in {'_', '-', '.'}): return false
  true

proc validEnvName*(name: string): bool =
  if name.len == 0 or not (name[0].isAlphaAscii or name[0] == '_'): return false
  for ch in name:
    if not (ch.isAlphaNumeric or ch == '_'): return false
  true

proc environmentNode(manifest: JsonNode): JsonNode =
  if manifest.kind == JObject and manifest.hasKey("environment"):
    return manifest["environment"]
  newJObject()

proc profileName*(project, manifest: JsonNode): string =
  ## A remotely supplied manifest cannot select another project's local secrets.
  result = common.getStr(project, "profile", common.getStr(project, "name"))
  if not validName(result):
    raise newException(OmniError, "Invalid local environment profile name")
  let declared = common.getStr(environmentNode(manifest), "profile")
  if declared.len > 0 and declared != result:
    raise newException(OmniError,
      "Manifest profile differs from the locally assigned project profile")

proc profilePath(root, name: string): string =
  if not validName(name): raise newException(OmniError, "Invalid environment profile name")
  result = root / "profiles" / (name & ".json")
  if symlinkExists(result):
    raise newException(OmniError, "Environment profile must not be a symbolic link")

proc readProfile(root, name: string): JsonNode =
  let path = profilePath(root, name)
  if not fileExists(path):
    return %*{"version": "absent", "variables": {}}
  let permissions = getFilePermissions(path)
  if permissions * {fpGroupRead, fpGroupWrite, fpGroupExec,
                    fpOthersRead, fpOthersWrite, fpOthersExec} != {}:
    raise newException(OmniError, "Environment profile must have private permissions (chmod 600)")
  try:
    result = readJson(path)
  except CatchableError:
    raise newException(OmniError, "Cannot read the environment profile JSON")
  if result.kind != JObject or not result.hasKey("variables") or result["variables"].kind != JObject:
    raise newException(OmniError, "Environment profile must contain a variables object")
  for key, value in result["variables"]:
    if not validEnvName(key) or value.kind != JString or '\0' in value.getStr:
      raise newException(OmniError, "Invalid environment profile variable")

proc profileVersion*(root: string, name: string): string =
  let path = profilePath(root, name)
  if not fileExists(path): return "absent"
  let profile = readProfile(root, name)
  # Detect manual edits as well as imports without exposing a hash of the secrets.
  digest(common.getStr(profile, "version") & ":" &
    $getLastModificationTime(path).toUnixFloat & ":" & $getFileSize(path))

proc declaredNames(envNode: JsonNode): seq[string] =
  if envNode.hasKey("required"):
    for name in strings(envNode["required"]):
      if name notin result: result.add(name)
  if envNode.hasKey("map"):
    for name, value in envNode["map"]:
      if name notin result: result.add(name)
  if envNode.hasKey("inherit"):
    for name in strings(envNode["inherit"]):
      if name notin result: result.add(name)

proc makeEnvironment(node, profile: JsonNode, strict: bool,
                     selected: ProjectSecrets): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for name in BaseInherited:
    if existsEnv(name): result[name] = getEnv(name)
  if not result.hasKey("PATH"): result["PATH"] = "/usr/local/bin:/usr/bin:/bin"
  result["PYTHONDONTWRITEBYTECODE"] = "1"
  # Additional inheritance is explicit; publisher credentials are not inherited by default.
  if node.hasKey("inherit"):
    for name in strings(node["inherit"]):
      if existsEnv(name): result[name] = getEnv(name)
  if node.hasKey("values"):
    for name, value in node["values"]: result[name] = value.getStr
  # Profiles may retain values from older revisions. Only the fixed baseline
  # and currently declared names enter a child process. Imported baseline values
  # also keep service recovery independent of the service manager's environment.
  var profiledNames = @BaseInherited
  for name in declaredNames(node):
    if name notin profiledNames: profiledNames.add(name)
  for name in profiledNames:
    if profile["variables"].hasKey(name): result[name] = profile["variables"][name].getStr
  # This local source selects its section from the registered project alone.
  # Its values override other layers without copying them into a profile.
  for name, value in selected.values:
    result[name] = value
  if node.hasKey("map"):
    for target, source in node["map"]:
      let sourceName = source.getStr.toUpperAscii
      if selected.values.hasKey(sourceName): result[target] = selected.values[sourceName]
  if strict and node.hasKey("required"):
    var missing: seq[string]
    for name in strings(node["required"]):
      if not result.hasKey(name) or result[name].len == 0: missing.add(name)
    if missing.len > 0:
      raise newException(OmniError, "Missing environment variables: " & missing.join(", "))

proc makeSnapshot(node, profile: JsonNode, selected: ProjectSecrets,
                  strict: bool): EnvironmentSnapshot =
  result.env = makeEnvironment(node, profile, strict, selected)
  # Every value from the selected section is secret, including undeclared names
  # and source values used by a manifest mapping.
  for key, value in selected.values:
    if value.len > 0 and value notin result.secrets: result.secrets.add(value)
  for key in declaredNames(node):
    if key notin BaseInherited and result.env.hasKey(key):
      let value = result.env[key]
      if value.len > 0 and value notin result.secrets: result.secrets.add(value)

proc snapshotEnvironment*(root: string, project: JsonNode, manifest: JsonNode,
                          strict = true): EnvironmentSnapshot =
  ## Values and redaction material come from the same profile/source reads.
  ## This object stays in memory; it must never be serialized into run state.
  let profile = readProfile(root, profileName(project, manifest))
  let selected = if project.hasKey("card_inputs"): cardSecrets(project) else: projectSecrets(root, project)
  makeSnapshot(environmentNode(manifest), profile, selected, strict)

proc buildEnvironment*(root: string, project: JsonNode,
                       manifest: JsonNode): StringTableRef =
  snapshotEnvironment(root, project, manifest).env

proc nativeControlEnvironment*(root: string, project, manifest: JsonNode): StringTableRef =
  ## A delegated adapter owns credential parsing. Its control plane must not
  ## read the shared key file or profiles, even during plan/prepare/diagnostics.
  ## The remote manifest cannot add inherited variables to this environment.
  discard profileName(project, manifest)
  result = newStringTable(modeCaseSensitive)
  for name in BaseInherited:
    if existsEnv(name): result[name] = getEnv(name)
  if not result.hasKey("PATH"): result["PATH"] = "/usr/local/bin:/usr/bin:/bin"
  result["PYTHONDONTWRITEBYTECODE"] = "1"

proc environmentFingerprint*(env: StringTableRef): string =
  ## Compare the complete effective environment across controller/worker restarts.
  ## Only the digest is persisted, locally; neither values nor this fingerprint
  ## belong in public reports. Sorting avoids process-dependent table ordering.
  var names: seq[string]
  for name, value in env: names.add(name)
  names.sort()
  var canonical = newJArray()
  for name in names: canonical.add(%(@[name, env[name]]))
  digest($canonical)

proc environmentFingerprint*(root: string, project: JsonNode, manifest: JsonNode): string =
  environmentFingerprint(buildEnvironment(root, project, manifest))

proc secretsFingerprint*(secrets: seq[string]): string =
  ## A local-only fingerprint of the redaction set, independent of PATH etc.
  var unique: seq[string]
  for value in secrets:
    if value.len > 0 and value notin unique: unique.add(value)
  unique.sort()
  let canonical = %unique
  digest($canonical)

proc checkEnvironment*(root: string, project: JsonNode, manifest: JsonNode): JsonNode =
  let name = profileName(project, manifest)
  let profile = readProfile(root, name)
  let selected = projectSecrets(root, project)
  let node = environmentNode(manifest)
  let env = makeSnapshot(node, profile, selected, false).env
  var present = newJArray()
  var missing = newJArray()
  var capturedBase = newJArray()
  var available: seq[string]
  for key, value in selected.values: available.add(key)
  available.sort()
  for key in BaseInherited:
    if profile["variables"].hasKey(key): capturedBase.add(%key)
  var checkedNames = declaredNames(node)
  for key in available:
    if key notin checkedNames: checkedNames.add(key)
  for key in checkedNames:
    if env.hasKey(key) and env[key].len > 0: present.add(%key)
    elif node.hasKey("required") and key in strings(node["required"]): missing.add(%key)
  %*{"profile": name, "version": profileVersion(root, name),
     "present": present, "missing": missing, "base_captured": capturedBase,
     "secrets_source": {"path": selected.source, "status": selected.status,
                        "section": selected.section, "available": available},
     "ok": missing.len == 0}

proc importEnvironment*(root: string, project: JsonNode, manifest: JsonNode): JsonNode =
  ensureState(root)
  let name = profileName(project, manifest)
  let profileDir = root / "profiles"
  createDir(profileDir)
  setFilePermissions(profileDir, {fpUserRead, fpUserWrite, fpUserExec})
  let lock = acquireLock(root / "locks" / ("profile-" & name & ".lock"))
  defer: releaseLock(lock)
  let node = environmentNode(manifest)
  let profile = readProfile(root, name)
  let previousVariables = $profile["variables"]
  var imported = newJArray()
  var missing = newJArray()
  var capturedBase = newJArray()
  for target in BaseInherited:
    if existsEnv(target):
      profile["variables"][target] = %getEnv(target)
      capturedBase.add(%target)
  for target in declaredNames(node):
    let source = if node.hasKey("map") and node["map"].hasKey(target):
        node["map"][target].getStr
      else: target
    if existsEnv(source) and getEnv(source).len > 0:
      profile["variables"][target] = %getEnv(source)
      imported.add(%target)
    else:
      missing.add(%target)
  if $profile["variables"] != previousVariables:
    profile["version"] = %newId("profile")
    profile["updated_at"] = %nowIso()
    writeJson(profilePath(root, name), profile)
    setFilePermissions(profilePath(root, name), {fpUserRead, fpUserWrite})
  result = %*{"profile": name, "imported": imported,
              "captured_base": capturedBase,
              "not_found_in_shell": missing, "version": profileVersion(root, name)}

proc secretValues*(root: string, project: JsonNode, manifest: JsonNode): seq[string] =
  snapshotEnvironment(root, project, manifest, false).secrets

proc redact*(text: string, secrets: seq[string]): string =
  type Span = tuple[first, limit: int]
  var spans: seq[Span]
  # Match the original text: replacing one secret first can destroy the match
  # for another overlapping secret and expose its remaining bytes.
  for value in secrets.filterIt(it.len > 0):
    var position = 0
    while position < text.len:
      let found = text.find(value, position)
      if found < 0: break
      spans.add((found, found + value.len))
      position = found + 1
  if spans.len == 0: return text
  spans.sort(proc(a, b: Span): int = cmp(a.first, b.first))
  var cursor = 0
  var first = spans[0].first
  var limit = spans[0].limit
  for index in 1..<spans.len:
    let span = spans[index]
    if span.first <= limit:
      limit = max(limit, span.limit)
    else:
      result.add(text[cursor..<first])
      result.add("[REDACTED]")
      cursor = limit
      first = span.first
      limit = span.limit
  result.add(text[cursor..<first])
  result.add("[REDACTED]")
  result.add(text[limit..<text.len])

proc safeLogPrefix*(data: string, secrets: seq[string], final: bool): tuple[text: string, consumed: int] =
  var longest = 0
  for secret in secrets: longest = max(longest, secret.len)
  var boundary = if final: data.len else: max(0, data.len - max(0, longest - 1))
  # Withhold an incomplete suffix and any complete match crossing the boundary;
  # a key written over multiple stdout writes must never escape in fragments.
  var adjusted = true
  while adjusted:
    adjusted = false
    for secret in secrets:
      if secret.len == 0: continue
      var found = data.find(secret)
      while found >= 0 and found < boundary:
        if found + secret.len > boundary:
          boundary = found
          adjusted = true
        found = data.find(secret, found + 1)
  result.consumed = boundary
  if boundary > 0: result.text = redact(data[0..<boundary], secrets)
