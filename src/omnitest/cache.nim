## Opt-in preparation caching. Test results are never reused across campaigns.
import std/[os, json, strutils, strtabs, sha1]
import ./[common, environment]

proc cacheLocation(root: string, project, unit: JsonNode): string =
  root / "cache" / digest(common.getStr(project, "path")) /
    (digest(common.getStr(unit, "id")) & ".json")

proc executableStamp(command, cwd: string, env: StringTableRef): string =
  var path = ""
  if command.contains('/'):
    path = if command.isAbsolute: command else: absolutePath(command, cwd)
  else:
    for folder in env.getOrDefault("PATH", "/usr/bin:/bin").split(':'):
      let candidate = (if folder.len == 0: cwd elif folder.isAbsolute: folder else: absolutePath(folder, cwd)) / command
      if fileExists(candidate):
        path = candidate
        break
  if path.len == 0 or not fileExists(path): return ""
  # Include the actual executable contents, rather than trusting its basename.
  path & ":" & ($secureHashFile(path)).toLowerAscii

proc preparationKey(root: string, run, project, unit: JsonNode): string =
  if common.getStr(unit, "kind") != "prepare" or not unit.hasKey("cache_inputs") or
      not unit.hasKey("cache_outputs"): return ""
  let inputs = strings(unit["cache_inputs"])
  let outputs = strings(unit["cache_outputs"])
  if inputs.len == 0 or outputs.len == 0: return ""
  let base = common.getStr(project, "path")
  let cwd = safePath(base, common.getStr(unit, "cwd", "."))
  let profile = profileName(project, run["manifest"])
  let env = buildEnvironment(root, project, run["manifest"])
  let effectiveFingerprint = environmentFingerprint(env)
  if effectiveFingerprint != common.getStr(run, "environment_fingerprint"): return ""
  let argv = strings(unit["argv"])
  let executable = executableStamp(argv[0], cwd, env)
  if executable.len == 0: return ""
  var material = %*{"format": 1, "argv": argv, "cwd": cwd,
    "profile_version": profileVersion(root, profile), "executable": executable,
    "effective_environment": effectiveFingerprint,
    "host_os": hostOS, "host_cpu": hostCPU, "inputs": {},
    "environment": run["manifest"]["environment"],
    "toolchains": run["manifest"]["toolchains"], "outputs": outputs}
  for relative in inputs:
    let path = safePath(base, relative)
    if not fileExists(path): return ""
    material["inputs"][relative] = %($secureHashFile(path)).toLowerAscii
  result = digest($material)

proc outputsPresent(project, unit: JsonNode): bool =
  if not unit.hasKey("cache_outputs"): return false
  for relative in strings(unit["cache_outputs"]):
    let path = safePath(common.getStr(project, "path"), relative)
    if not fileExists(path) and not dirExists(path): return false
  true

proc restorePreparation*(root: string, run, project, unit: JsonNode): bool =
  let key = preparationKey(root, run, project, unit)
  if key.len == 0 or not outputsPresent(project, unit): return false
  let path = cacheLocation(root, project, unit)
  if not fileExists(path): return false
  var record: JsonNode
  try: record = readJson(path)
  except CatchableError: return false
  if common.getStr(record, "key") != key: return false
  unit["status"] = %"passed"
  unit["cache_hit"] = %true
  unit["cached_from_run"] = %common.getStr(record, "run_id")
  unit["cached_at"] = %common.getStr(record, "created_at")
  true

proc rememberPreparation*(root: string, run, project, unit: JsonNode) =
  if common.getStr(unit, "status") != "passed" or getBool(unit, "had_failure"): return
  let key = preparationKey(root, run, project, unit)
  if key.len == 0 or not outputsPresent(project, unit): return
  writeJson(cacheLocation(root, project, unit), %*{"key": key,
    "run_id": common.getStr(run, "id"), "created_at": nowIso()})
