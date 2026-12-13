## Local references for native campaigns. This module never reads credentials,
## creates an authorization, or changes the referenced evidence or ledger.
import std/[json, os, strutils, algorithm]
import posix
import ./common, ./yek

const BindingRoles = ["financial_parent", "offline_evidence", "credentials",
  "authorization", "budget_allowance"]

proc validIdentifier(value: string): bool =
  if value.len == 0 or value.len > 128 or value in [".", ".."]: return false
  for character in value:
    if not (character.isAlphaNumeric or character in {'_', '-', '.'}): return false
  true

proc invalid(message: string) {.noreturn.} =
  raise newException(OmniError, "Invalid native bindings: " & message)

proc allowed(node: JsonNode, fields: openArray[string]) =
  for field, value in node:
    if field notin fields: invalid("unsupported field in a local binding record")

proc requiredString(node: JsonNode, field: string): string =
  if not node.hasKey(field) or node[field].kind != JString:
    invalid("field '" & field & "' must be a string")
  result = node[field].getStr
  if result.strip.len == 0 or '\0' in result:
    invalid("field '" & field & "' must be non-empty and contain no NUL characters")

proc requiredPath(node: JsonNode, field: string): string =
  result = requiredString(node, field)
  if not result.isAbsolute:
    invalid("field '" & field & "' must be an absolute local path")
  result = result.normalizedPath

proc nativeBindingsPath*(root: string, project: JsonNode): string =
  let profile = common.getStr(project, "profile", common.getStr(project, "name"))
  if not validIdentifier(profile): invalid("the registered project profile is invalid")
  root / "native-bindings" / (profile & ".json")

proc readBindingFile(path: string): JsonNode =
  let descriptor = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK)
  if descriptor < 0:
    raise newException(OmniError,
      "Cannot read native bindings; configure the local references with omnitest native configure")
  defer: discard posix.close(descriptor)
  var information: Stat
  if fstat(descriptor, information) != 0 or not S_ISREG(information.st_mode):
    invalid("the configuration must be a readable regular JSON file")
  var contents = ""
  var buffer: array[8192, char]
  while true:
    let count = posix.read(descriptor, addr buffer[0], buffer.len)
    if count < 0:
      if errno == EINTR: continue
      invalid("the configuration file could not be read")
    if count == 0: break
    let offset = contents.len
    contents.setLen(offset + count)
    copyMem(addr contents[offset], addr buffer[0], count)
  try: result = parseJson(contents)
  except CatchableError: invalid("the configuration is not valid JSON")

proc normalizeBinding(project, node: JsonNode): JsonNode =
  if node == nil or node.kind != JObject: invalid("each reference must contain a typed object")
  let kind = requiredString(node, "kind")
  case kind
  of "path", "authorization":
    allowed(node, ["kind", "path"])
    result = %*{"kind": kind, "path": requiredPath(node, "path")}
  of "credentials":
    allowed(node, ["kind", "key_file", "section", "allow_shared_key_file"])
    let section = canonicalProject(requiredString(node, "section"))
    if section != canonicalProject(common.getStr(project, "name")):
      invalid("the credentials section must belong to the registered project")
    if not node.hasKey("allow_shared_key_file") or node["allow_shared_key_file"].kind != JBool:
      invalid("credentials require an explicit boolean allow_shared_key_file")
    result = %*{"kind": kind, "key_file": requiredPath(node, "key_file"),
      "section": section, "allow_shared_key_file": node["allow_shared_key_file"]}
  of "budget_allowance":
    allowed(node, ["kind", "id"])
    let id = requiredString(node, "id")
    if not validIdentifier(id): invalid("the budget allowance identifier is invalid")
    result = %*{"kind": kind, "id": id}
  else:
    invalid("unsupported local binding kind")

proc normalizeConfiguration(project, value: JsonNode, importing = false): JsonNode =
  if value == nil or value.kind != JObject: invalid("configuration must be a JSON object")
  allowed(value, ["schema_version", "project", "bindings"])
  if not value.hasKey("schema_version") or value["schema_version"].kind != JInt or
      value["schema_version"].getBiggestInt != 1:
    invalid("schema_version must be 1")
  let localName = common.getStr(project, "name")
  if not validIdentifier(localName): invalid("the registered project name is invalid")
  let owner = if importing and not value.hasKey("project"): localName
    else: requiredString(value, "project")
  if owner != localName and not (importing and canonicalProject(owner) == canonicalProject(localName)):
    invalid("configuration belongs to a different registered project")
  if not value.hasKey("bindings") or value["bindings"].kind != JObject:
    invalid("bindings must be an object of local references")
  result = %*{"schema_version": 1, "project": localName, "bindings": {}}
  for reference, binding in value["bindings"]:
    if not validIdentifier(reference): invalid("a local reference identifier is invalid")
    result["bindings"][reference] = normalizeBinding(project, binding)

proc configureNativeBindings*(root: string, project: JsonNode, filePath: string): JsonNode =
  ## This explicit local operation imports references only. In particular it
  ## cannot derive authorization or account identity from a remote manifest.
  let configured = normalizeConfiguration(project, readBindingFile(filePath), importing = true)
  let destination = nativeBindingsPath(root, project)
  ensureState(root)
  createDir(parentDir(destination))
  setFilePermissions(parentDir(destination), {fpUserRead, fpUserWrite, fpUserExec})
  let lock = acquireLock(root / "locks" / ("native-bindings-" & digest(destination) & ".lock"))
  defer: releaseLock(lock)
  if symlinkExists(destination) or dirExists(destination):
    invalid("the local configuration destination must be a regular file")
  writeJson(destination, configured)
  var references: seq[string]
  for reference, value in configured["bindings"]: references.add(reference)
  references.sort()
  %*{"project": common.getStr(project, "name"), "path": destination,
    "bindings": references, "status": "configured"}

proc loadNativeBindings*(root: string, project, campaign: JsonNode): JsonNode =
  if campaign == nil or campaign.kind != JObject or not campaign.hasKey("bindings") or
      campaign["bindings"].kind != JObject:
    invalid("the campaign has no valid binding references")
  let requested = campaign["bindings"]
  for role, reference in requested:
    if role notin BindingRoles: invalid("the campaign requests an unsupported binding role")
    if reference.kind != JString or not validIdentifier(reference.getStr):
      invalid("campaign bindings must be local reference identifiers")
  if common.getStr(campaign, "adapter") == "nimagent":
    for role in BindingRoles:
      if not requested.hasKey(role): invalid("NimAgent requires the local binding role '" & role & "'")
  result = newJObject()
  if requested.len == 0: return
  let path = nativeBindingsPath(root, project)
  if symlinkExists(path): invalid("the local configuration must not be a symbolic link")
  let configured = normalizeConfiguration(project, readBindingFile(path))
  for role, reference in requested:
    if not configured["bindings"].hasKey(reference.getStr):
      invalid("missing local reference for role '" & role & "'; configure this project explicitly")
    let binding = configured["bindings"][reference.getStr]
    let expectedKind = if role in ["financial_parent", "offline_evidence"]: "path" else: role
    if common.getStr(binding, "kind") != expectedKind:
      invalid("the local reference for role '" & role & "' has the wrong kind")
    result[role] = binding.copy()
