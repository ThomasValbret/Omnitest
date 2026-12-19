## Non-destructive diagnostics continue collecting independent project problems.
import std/[json, os, strtabs, strutils]
from posix import access, X_OK, R_OK, lstat, stat, Stat, S_ISREG, errno, ENOENT
import ./common, ./environment, ./manifest, ./projects, ./yek, ./native_bindings

proc manifestPath*(project: JsonNode): string =
  safePath(common.getStr(project, "path"),
    common.getStr(project, "manifest", ".omnitest.json"))

proc manifestEntryExists*(path: string): bool =
  ## fileExists deliberately ignores FIFOs/sockets. They are occupied paths,
  ## not missing manifests that init may replace.
  var information: Stat
  if lstat(path.cstring, information) == 0: return true
  if errno == ENOENT: return false
  raise newException(OmniError, "Cannot inspect the project manifest path; check its parent directories and permissions")

proc inspectManifest*(project: JsonNode): tuple[value, info: JsonNode] =
  result.value = newJNull()
  let name = common.getStr(project, "name")
  result.info = %*{"status": "missing", "hint": "Run omnitest init " & name &
    ", then review and commit the project manifest."}
  try:
    let path = manifestPath(project)
    result.info["path"] = %path
    if dirExists(path):
      result.info["status"] = %"invalid"
      result.info["reason"] = %"A directory occupies the manifest filename."
      result.info["hint"] = %"Select a regular project manifest file; the directory was left unchanged."
      return
    if not manifestEntryExists(path): return
    result.value = loadManifest(path)
    result.info["status"] = %"ready"
    result.info["hint"] = %""
  except CatchableError:
    result.info["status"] = %"invalid"
    # Unvalidated field names and unit identifiers can contain arbitrary input.
    # Do not echo them when a damaged manifest/profile prevents reliable masking.
    result.info["reason"] = %"Project manifest could not be validated; check its file type, JSON, schema, dependencies and paths."
    result.info["hint"] = %"Correct the existing manifest; omnitest init will not overwrite it."

proc diagnosticSecrets*(root: string, project, parsed: JsonNode): seq[string] =
  # Native public diagnostics are an allowlisted projection, not raw logs.
  # Their delegated reader is the only component allowed to parse credentials.
  if isNativeManifest(parsed): return @[]
  let source = if parsed != nil and parsed.kind == JObject: parsed
    else: %*{"environment": {}}
  try: return snapshotEnvironment(root, project, source, strict = false).secrets
  except CatchableError:
    # A damaged profile must not prevent masking the separate local .yek file.
    try:
      let selected = projectSecrets(root, project)
      for key, value in selected.values:
        if value.len > 0: result.add(value)
    except CatchableError: discard

proc inspectNativeEnvironment(root: string, project, parsed: JsonNode): JsonNode =
  let campaign = selectedNativeCampaign(parsed)
  discard nativeControlEnvironment(root, project, parsed)
  let bindings = loadNativeBindings(root, project, campaign)
  result = %*{"ok": true, "profile": profileName(project, parsed), "present": [], "missing": [],
    "mode": "native_control", "bindings_status": "resolved", "credentials_checked": false,
    "authorization_status": "not_verified", "secrets_source": {"status": "not_required"},
    "scope": "Local reference and file metadata only; the native adapter validates credentials and plan authorization."}
  if bindings.hasKey("credentials"):
    let credentials = bindings["credentials"]
    let path = common.getStr(credentials, "key_file")
    var fileStatus = "available"
    var information: Stat
    if stat(path.cstring, information) != 0: fileStatus = "missing_or_inaccessible"
    elif not S_ISREG(information.st_mode): fileStatus = "not_regular"
    elif access(path.cstring, R_OK) != 0: fileStatus = "unreadable"
    result["secrets_source"] = %*{"status": "delegated", "reader": common.getStr(campaign, "adapter"),
      "path": path, "section": common.getStr(credentials, "section"), "file_status": fileStatus,
      "allow_shared_key_file": getBool(credentials, "allow_shared_key_file"), "values_loaded": false}
    if fileStatus != "available":
      result["ok"] = %false
      result["reason"] = %"The configured native credential source is not an accessible regular file."

proc inspectEnvironment*(root: string, project, parsed, manifestInfo: JsonNode): JsonNode =
  let hasManifest = parsed != nil and parsed.kind == JObject
  let native = hasManifest and isNativeManifest(parsed)
  let source = if hasManifest: parsed else: %*{"environment": {}}
  try:
    result = if native: inspectNativeEnvironment(root, project, parsed)
      else: checkEnvironment(root, project, source)
  except CatchableError as error:
    result = %*{"ok": false, "status": "unavailable", "reason": error.msg,
      "hint": if native: "Configure this project's native bindings; credential contents remain delegated to its adapter."
        else: "Check the local profile and configured .yek file; do not copy secret values into the manifest."}
  result["requirements_checked"] = %(hasManifest and not native)
  result["manifest"] = manifestInfo
  result["manifest_ready"] = %hasManifest

proc redactDiagnostic*(value: JsonNode, secrets: seq[string]): JsonNode =
  ## Redact string values, never serialized JSON syntax (a secret such as "true"
  ## or "1" must not turn a boolean/number into invalid JSON).
  case value.kind
  of JString: result = %redact(value.getStr, secrets)
  of JObject:
    result = newJObject()
    for key, child in value: result[key] = redactDiagnostic(child, secrets)
  of JArray:
    result = newJArray()
    for child in value: result.add redactDiagnostic(child, secrets)
  else: result = value

proc executableAvailable(command, cwd: string, env: StringTableRef): bool =
  if command.contains('/'):
    let path = if command.isAbsolute: command else: absolutePath(command, cwd)
    return fileExists(path) and access(path.cstring, X_OK) == 0
  for entry in env.getOrDefault("PATH", "/usr/local/bin:/usr/bin:/bin").split(':'):
    let directory = if entry.len == 0: cwd
      elif entry.isAbsolute: entry else: absolutePath(entry, cwd)
    let path = directory / command
    if fileExists(path) and access(path.cstring, X_OK) == 0: return true

proc commandChecks(project, parsed: JsonNode, env: StringTableRef): JsonNode =
  result = %*{"ok": true, "checks": [], "preparation_declared": parsed["prepare"].len > 0}
  for category in ["prepare", "tests", "suites"]:
    for unit in parsed[category]:
      let command = if category == "suites" and common.getStr(unit, "adapter") == "nim":
          common.getStr(unit, "compiler", "nim")
        else: strings(unit["argv"])[0]
      var ready = false
      var status = "missing_executable"
      try:
        let cwd = safePath(common.getStr(project, "path"), common.getStr(unit, "cwd", "."))
        if not dirExists(cwd): status = "missing_directory"
        else:
          ready = executableAvailable(command, cwd, env)
          if ready: status = "ready"
      except CatchableError: status = "invalid_directory"
      if not ready: result["ok"] = %false
      result["checks"].add(%*{"id": common.getStr(unit, "id"), "phase": category,
        "command": command, "status": status, "ok": ready,
        "hint": if ready: "" else: "Install this executable or satisfy the declared preparation, then check again."})

proc nativeCommandChecks(project, parsed: JsonNode, env: StringTableRef): JsonNode =
  let campaign = selectedNativeCampaign(parsed)
  result = %*{"ok": true, "checks": [], "probes_executed": false}
  for item in [("native-adapter", strings(campaign["adapter_argv"])[0]), ("tmux", "tmux")]:
    let ready = executableAvailable(item[1], common.getStr(project, "path"), env)
    result["checks"].add(%*{"id": item[0], "phase": "native", "command": item[1],
      "ok": ready, "status": if ready: "ready" else: "missing_executable",
      "hint": if ready: "" else: "Install the declared executable before starting this native campaign."})
    if not ready: result["ok"] = %false

proc diagnoseProject*(root: string, project: JsonNode, checkPrograms = true): JsonNode =
  result = %*{"project": common.getStr(project, "name"), "display_name": projectLabel(project),
    "secrets_section": credentialSection(project), "path": common.getStr(project, "path"),
    "ok": true, "issues": []}
  let repository = projectAvailability(project)
  result["repository"] = repository
  if getBool(repository, "runnable") and not getBool(repository, "syncable"):
    result["warnings"] = %*[{"area": "synchronization", "reason": common.getStr(repository, "reason"),
      "hint": common.getStr(repository, "hint")}]
  result["source_sha"] = %common.getStr(repository, "head_sha")
  if not getBool(repository, "runnable"):
    result["ok"] = %false
    result["issues"].add(%*{"area": "repository", "status": common.getStr(repository, "status"),
      "reason": common.getStr(repository, "reason"), "hint": common.getStr(repository, "hint")})
  let inspected = inspectManifest(project)
  var secrets = diagnosticSecrets(root, project, inspected.value)
  result["manifest"] = inspected.info
  if common.getStr(inspected.info, "status") != "ready":
    result["ok"] = %false
    result["issues"].add(%*{"area": "manifest", "status": common.getStr(inspected.info, "status"),
      "reason": common.getStr(inspected.info, "reason", "A test manifest is required for a campaign."),
      "hint": common.getStr(inspected.info, "hint")})
  let environment = inspectEnvironment(root, project, inspected.value, inspected.info)
  result["environment"] = environment
  if not getBool(environment, "ok"):
    result["ok"] = %false
    result["issues"].add(%*{"area": "environment", "status": "unavailable",
      "reason": common.getStr(environment, "reason", "Required environment variables are missing."),
      "hint": "Check the named variables with omnitest env check " & common.getStr(project, "name") & "."})
  result["toolchains"] = %*{"status": "not_checked", "checks": []}
  result["commands"] = %*{"status": "not_checked", "checks": []}
  if inspected.value.kind == JObject and checkPrograms and getBool(repository, "runnable"):
    try:
      let native = isNativeManifest(inspected.value)
      if native:
        result["commands"] = nativeCommandChecks(project, inspected.value,
          nativeControlEnvironment(root, project, inspected.value))
        result["toolchains"] = %*{"status": "delegated", "checks": [],
          "reason": "Native preparation verifies its own executable identities and reusable receipts."}
      else:
        let snapshot = snapshotEnvironment(root, project, inspected.value, strict = false)
        for secret in snapshot.secrets:
          if secret notin secrets: secrets.add secret
        result["commands"] = commandChecks(project, inspected.value, snapshot.env)
        result["toolchains"] = checkToolchains(common.getStr(project, "path"), inspected.value, snapshot.env)
      for area in (if native: @["commands"] else: @["commands", "toolchains"]):
        if not getBool(result[area], "ok"):
          result["ok"] = %false
          result["issues"].add(%*{"area": area, "status": "unavailable",
            "reason": "One or more declared executables or toolchains are unavailable.",
            "hint": "See the individual checks; preparation may create project-local executables."})
    except CatchableError as error:
      result["ok"] = %false
      result["issues"].add(%*{"area": "commands", "status": "unavailable", "reason": error.msg})
  if not checkPrograms: result["scope"] = %"inventory; command and version probes were not run"
  result = redactDiagnostic(result, secrets)
