import std/[os, strutils, json, tables, sets, monotimes, times]
import omnitest/[common, storage, manifest, environment, projects, publisher, runtime, selection, diagnostics]

const Version = OmnitestVersion
const Help = """
Omnitest — durable test campaigns for Nim and Python

  omnitest setup --root /home/work --results-repo <git-url> [--results-branch results]
  omnitest setup --secrets-file /home/work/.sec/.yek
  omnitest discover | projects [--root <directory>]
  omnitest add <git-url> [--name alias]
  omnitest register <path> [--name alias]
  omnitest init <project-or-path>
  omnitest env import <project> --declared
  omnitest env check <project>
  omnitest plan <project> | doctor [project]
  omnitest <project> [--wait] [--new] [--offline] [--suite id] [--no-publish]
  omnitest run <project> [same options]
  omnitest resume <project-or-run-id> [--wait]
  omnitest status [project-or-run-id] [--json]
  omnitest logs <project-or-run-id> [--follow]
  omnitest stop <project-or-run-id>
  omnitest report <project-or-run-id>
  omnitest publish [project-or-run-id] [--pending]
  omnitest clean <project>
  omnitest serve [--once]
  omnitest service install [--enable] [--linger]
  omnitest service start | stop | status

Global: --state <directory> (or OMNITEST_HOME), --json, --help, --version.
The default command detaches execution from the terminal. --wait returns the test result.
Commands never create a project branch or worktree. Secrets stay in .yek or local profiles.
Both discover and projects rescan existing repositories. --root saves the workspace root.
Project selectors ignore case and accept nimagent/nimagentlibrary or a checkout path.
Doctor without a project inventories the workspace without executing project probes.
"""

type Arguments = object
  positional: seq[string]
  options: Table[string, string]

proc parseArguments(values: seq[string]): Arguments =
  let booleans = ["wait", "new", "offline", "no-publish", "json", "declared", "follow",
    "pending", "once", "enable", "linger", "help", "version"]
  let valued = ["state", "name", "root", "results-repo", "results-branch", "suite", "interval", "secrets-file"]
  var i = 0
  while i < values.len:
    let item = values[i]
    if item in ["-h", "--help"]: result.options["help"] = "true"
    elif item == "-v": result.options["version"] = "true"
    elif item.startsWith("--"):
      let parts = item[2..^1].split('=', 1)
      let key = parts[0]
      if key in booleans:
        if parts.len > 1: raise newException(OmniError, "Flag takes no value: --" & key)
        result.options[key] = "true"
      elif key in valued:
        if parts.len > 1: result.options[key] = parts[1]
        else:
          inc i
          if i >= values.len or values[i].startsWith("--"):
            raise newException(OmniError, "Missing value for --" & key)
          result.options[key] = values[i]
      else: raise newException(OmniError, "Unknown option: --" & key)
    else: result.positional.add item
    inc i

proc opt(args: Arguments, key: string, fallback = ""): string = args.options.getOrDefault(key, fallback)
proc flag(args: Arguments, key: string): bool = args.options.hasKey(key)
proc at(args: Arguments, index: int, usage: string): string =
  if index >= args.positional.len: raise newException(OmniError, usage)
  args.positional[index]

proc validateArguments(args: Arguments) =
  let command = args.positional[0]
  var maximum = 1
  var minimum = 1
  var allowed: seq[string] = @["state", "json", "help", "version"]
  case command
  of "setup": allowed.add @["root", "results-repo", "results-branch", "interval", "secrets-file"]
  of "discover", "projects": allowed.add "root"
  of "add", "register", "init":
    minimum = 2; maximum = 2
    allowed.add "name"
  of "env":
    minimum = 3; maximum = 3
    if args.positional.len > 1 and args.positional[1] == "import": allowed.add "declared"
  of "doctor", "status", "publish":
    maximum = 2
    if command == "publish": allowed.add "pending"
  of "plan", "stop", "report", "clean", "__run", "__worker": minimum = 2; maximum = 2
  of "run":
    minimum = 2; maximum = 2
    allowed.add @["wait", "new", "offline", "suite", "no-publish"]
  of "resume":
    minimum = 2; maximum = 2
    allowed.add "wait"
  of "logs":
    minimum = 2; maximum = 2
    allowed.add "follow"
  of "serve": allowed.add "once"
  of "service":
    minimum = 2; maximum = 2
    if args.positional.len > 1 and args.positional[1] == "install": allowed.add @["enable", "linger"]
  else: allowed.add @["wait", "new", "offline", "suite", "no-publish"]
  if args.positional.len < minimum or args.positional.len > maximum:
    raise newException(OmniError, "Wrong number of arguments for " & command & "; see omnitest --help")
  for argument in args.positional:
    if argument.strip.len == 0:
      raise newException(OmniError, "Project or campaign selector must be non-empty")
  for option in ["root", "name", "suite"]:
    if flag(args, option) and opt(args, option).strip.len == 0:
      raise newException(OmniError, "Option --" & option & " requires a non-empty value")
  for option in args.options.keys:
    if option notin allowed:
      raise newException(OmniError, "Option --" & option & " is not supported by " & command)

proc localManifest(project: JsonNode): JsonNode =
  let location = manifestPath(project)
  if dirExists(location):
    raise newException(OmniError, "A directory occupies the project manifest filename; select a regular manifest file")
  if not manifestEntryExists(location):
    raise newException(OmniError, "Project manifest missing. Run omnitest init " & common.getStr(project, "name"))
  loadManifest(location)

proc runSummary(run: JsonNode): JsonNode =
  var reasons = newJArray()
  if common.getStr(run, "reason").len > 0:
    reasons.add(%*{"area": "campaign", "reason": common.getStr(run, "reason")})
  if run.hasKey("units"):
    for unit in run["units"]:
      if common.getStr(unit, "reason").len > 0:
        reasons.add(%*{"area": "unit", "unit": common.getStr(unit, "id"),
          "reason": common.getStr(unit, "reason")})
      if unit.hasKey("attempts") and unit["attempts"].len > 0:
        let attempt = unit["attempts"][unit["attempts"].len - 1]
        if common.getStr(attempt, "reason").len > 0:
          reasons.add(%*{"area": "unit", "unit": common.getStr(unit, "id"),
            "reason": common.getStr(attempt, "reason")})
  result = %*{"id": common.getStr(run, "id"), "project": common.getStr(run, "project"),
    "status": common.getStr(run, "status"), "source_sha": common.getStr(run, "source_sha"),
    "created_at": common.getStr(run, "created_at"), "complete": getBool(run, "complete")}
  if run.hasKey("publication"): result["publication"] = run["publication"]
  if run.hasKey("cleanup_status"): result["cleanup_status"] = run["cleanup_status"]
  if reasons.len > 0: result["diagnostics"] = reasons
  if run.hasKey("manifest"):
    let project = if run.hasKey("project_record"): run["project_record"]
      else: %*{"name": common.getStr(run, "project"),
        "profile": common.getStr(run, "profile", common.getStr(run, "project")),
        "path": common.getStr(run, "path")}
    result = redactDiagnostic(result, diagnosticSecrets(stateRoot(), project, run["manifest"]))

proc showRun(run: JsonNode, asJson = false) =
  let summary = runSummary(run)
  if asJson:
    echo pretty(summary)
  else:
    var line = common.getStr(summary, "id") & "  " & common.getStr(summary, "project") & "  " & common.getStr(summary, "status")
    if summary.hasKey("publication"): line.add "  publication=" & common.getStr(summary["publication"], "status", "pending")
    echo line
    if summary.hasKey("diagnostics"):
      for entry in summary["diagnostics"]:
        echo "  " & common.getStr(entry, "unit", "campaign") & ": " & common.getStr(entry, "reason")

proc campaignExit(run: JsonNode): int =
  case common.getStr(run, "status")
  of "passed": 0
  of "failed": 1
  else: 2

proc dispatchRun(root: string, store: Store, initial: JsonNode)

proc needsRecovery(run: JsonNode): bool =
  (getBool(run, "execution_complete") and not getBool(run, "complete")) or
    (not getBool(run, "execution_complete") and
     common.getStr(run, "status") in ["queued", "running", "interrupted", "blocked"])

proc waitCampaign(root: string, store: Store, id: string, asJson: bool): int =
  var previous = ""
  var absentSince = getMonoTime()
  var restarts = 0
  while true:
    let run = getRun(store, id)
    if run.kind == JNull: raise newException(OmniError, "Campaign vanished from state")
    let status = common.getStr(run, "status")
    if status != previous and not asJson:
      showRun(run)
      previous = status
    if getBool(run, "complete"):
      if asJson: showRun(run, true)
      return campaignExit(run)
    let identity = common.getStr(run, "controller_identity")
    if identityAlive(identity):
      absentSince = getMonoTime()
    elif (getMonoTime() - absentSince).inMilliseconds >= 1000:
      if restarts >= 3:
        raise newException(OmniError,
          "Controller could not recover after three restarts; inspect logs and use omnitest resume " & id)
      inc restarts
      try: dispatchRun(root, store, run)
      except LockBusyError:
        # A concurrent controller can hold the lock before its identity is saved.
        # Leave it one startup interval, and bound repeated failures.
        discard
      absentSince = getMonoTime()
    reapChildren()
    sleep(200)

proc selectSuite(parsed: JsonNode, selector: string) =
  var byId = initTable[string, JsonNode]()
  var selectedExists = false
  for category in ["prepare", "tests", "suites"]:
    for item in parsed[category]:
      let id = common.getStr(item, "id")
      byId[id] = item
      if category != "prepare" and id == selector: selectedExists = true
  if not selectedExists: raise newException(OmniError, "Unknown suite: " & selector)
  var selected = initHashSet[string]()
  proc includeDependencies(id: string) =
    if id in selected: return
    selected.incl(id)
    if not byId.hasKey(id): raise newException(OmniError, "Unknown prerequisite: " & id)
    for dependency in strings(byId[id]["depends_on"]): includeDependencies(dependency)
  includeDependencies(selector)
  for category in ["prepare", "tests", "suites"]:
    var kept = newJArray()
    for item in parsed[category]:
      if common.getStr(item, "id") in selected: kept.add item
    parsed[category] = kept

proc dispatchRun(root: string, store: Store, initial: JsonNode) =
  let id = common.getStr(initial, "id")
  let name = common.getStr(initial, "project")
  if identityAlive(common.getStr(initial, "controller_identity")): return
  let lock = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
  try:
    let current = getRun(store, id)
    if getBool(current, "execution_complete") and getBool(current, "complete"): return
    if identityAlive(common.getStr(current, "controller_identity")): return
    let stopFile = root / "runs" / id / "stop.request"
    if fileExists(stopFile): removeFile(stopFile)
    current["complete"] = %false
    if not getBool(current, "execution_complete"): current["status"] = %"queued"
    putRun(store, current)
  finally: releaseLock(lock)
  discard startDetached(root, id)

proc startProject(root: string, store: Store, name: string, args: Arguments): int =
  let project = projectByName(root, store, name)
  let projectName = common.getStr(project, "name")
  let previousRuns = listRuns(store, projectName)
  var chosen = newJNull()
  if not flag(args, "new") and previousRuns.len > 0:
    let previous = previousRuns[0]
    if needsRecovery(previous):
      chosen = previous
  if chosen.kind == JNull:
    let lock = acquireLock(root / "locks" / ("project-" & digest(projectName) & ".lock"))
    try:
      # Recheck under the project lock to serialize concurrent submissions.
      if not flag(args, "new"):
        let freshRuns = listRuns(store, projectName)
        if freshRuns.len > 0:
          let previous = freshRuns[0]
          if needsRecovery(previous):
            chosen = previous
      if chosen.kind == JNull:
        var parsed: JsonNode
        var sha: string
        if flag(args, "offline"):
          let workerLock = acquireLock(root / "locks" / ("worker-" & digest(projectName) & ".lock"))
          try:
            parsed = localManifest(project)
            sha = currentSha(project)
            let dirty = runCmd(@["git", "status", "--porcelain", "--untracked-files=no"], common.getStr(project, "path"))
            if dirty.code != 0 or dirty.output.strip.len != 0:
              raise newException(OmniError, "Tracked local changes must be committed before a campaign")
          finally: releaseLock(workerLock)
        else:
          let prepared = syncProject(root, project, lockHeld = true)
          parsed = prepared.manifest
          sha = prepared.sha
        if flag(args, "suite"):
          selectSuite(parsed, opt(args, "suite"))
        if flag(args, "no-publish"):
          parsed["publication"] = %*{"enabled": false}
        discard buildEnvironment(root, project, parsed)
        chosen = createRun(root, store, project, parsed, sha)
        chosen["offline"] = %flag(args, "offline")
        putRun(store, chosen)
        if flag(args, "new"):
          # A previous controller may have completed before this lock was held.
          # Never replace its completed result with a pre-lock snapshot.
          for oldRun in listRuns(store, projectName):
            if common.getStr(oldRun, "id") != common.getStr(chosen, "id") and
                common.getStr(oldRun, "status") in ["queued", "running"]:
              oldRun["status"] = %"interrupted"
              oldRun["complete"] = %true
              oldRun["execution_complete"] = %true
              oldRun["reason"] = %"A newer campaign was explicitly requested"
              putRun(store, oldRun)
    finally: releaseLock(lock)
  let id = common.getStr(chosen, "id")
  dispatchRun(root, store, chosen)
  if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
  showRun(chosen, flag(args, "json"))
  0

proc publishSelected(root: string, store: Store, selector: string): int =
  let records = if selector.len == 0: listRuns(store) else: @[selectRun(root, store, selector)]
  for run in records:
    if not getBool(run, "execution_complete"): continue
    if common.getStr(run, "status") notin ["passed", "failed", "blocked", "interrupted"]: continue
    if run.hasKey("publication") and common.getStr(run["publication"], "status") in ["published", "disabled"]: continue
    let publication = publishRun(root, run)
    # Re-read: publishing never replaces a newer runtime record with an old snapshot.
    let updated = getRun(store, common.getStr(run, "id"))
    updated["publication"] = publication
    putRun(store, updated)
    showRun(updated)
    if common.getStr(publication, "status") notin ["published", "disabled"]: result = 2

proc safeLogPrefix(data: string, secrets: seq[string], final: bool): tuple[text: string, consumed: int] =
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

proc logs(root: string, store: Store, selector: string, follow: bool) =
  var offsets = initTable[string, int]()
  let runId = common.getStr(selectRun(root, store, selector), "id")
  while true:
    let run = getRun(store, runId)
    let project = if run.hasKey("project_record"): run["project_record"]
      else: getProject(store, common.getStr(run, "project"))
    if project.kind == JNull:
      raise newException(OmniError, "Campaign project is unavailable; cannot safely display its logs")
    let snapshot = snapshotEnvironment(root, project, run["manifest"], strict = false)
    let expectedSecrets = common.getStr(run, "secrets_fingerprint")
    let sameSecrets = if expectedSecrets.len > 0:
        secretsFingerprint(snapshot.secrets) == expectedSecrets
      else: environmentFingerprint(snapshot.env) == common.getStr(run, "environment_fingerprint")
    if not sameSecrets:
      raise newException(OmniError,
        "Campaign secrets changed; log display is blocked because old values can no longer be masked")
    let secrets = snapshot.secrets
    let finished = not follow or getBool(run, "complete") or
      common.getStr(run, "status") in ["passed", "failed", "blocked", "interrupted"]
    if run.hasKey("units"):
      for unit in run["units"]:
        if not unit.hasKey("attempts"): continue
        for attempt in unit["attempts"]:
          let path = common.getStr(attempt, "log_path")
          if path.len == 0 or not fileExists(path): continue
          let data = readFile(path)
          let offset = offsets.getOrDefault(path, 0)
          if data.len > offset:
            let chunk = safeLogPrefix(data[offset..^1], secrets, finished or
              common.getStr(attempt, "status") notin ["running", "dispatching"])
            stdout.write chunk.text
            stdout.flushFile()
            offsets[path] = offset + chunk.consumed
    if finished: break
    sleep(200)

proc serviceCommand(root: string, args: Arguments): int =
  let action = at(args, 1, "Usage: omnitest service install|start|stop|status")
  if action == "install":
    let location = getHomeDir() / ".config/systemd/user/omnitest.service"
    createDir(parentDir(location))
    proc unitQuote(value: string): string = value.replace("%", "%%").escape
    let body = "[Unit]\nDescription=Omnitest persistent test campaign supervisor\nAfter=network.target\n\n" &
      "[Service]\nType=simple\nExecStart=" & unitQuote(getAppFilename()) & " --state " & unitQuote(root) & " serve\n" &
      "Environment=" & unitQuote("PATH=" & getEnv("PATH", "/usr/local/bin:/usr/bin:/bin")) & "\n" &
      "Restart=on-failure\nRestartSec=3\nUMask=0077\nKillMode=process\nTimeoutStopSec=10\n\n" &
      "[Install]\nWantedBy=default.target\n"
    writeFile(location, body)
    discard checkedCmd(@["systemctl", "--user", "daemon-reload"])
    if flag(args, "linger"):
      discard checkedCmd(@["loginctl", "enable-linger"])
    if flag(args, "enable"):
      discard checkedCmd(@["systemctl", "--user", "enable", "--now", "omnitest.service"])
    echo "Installed " & location
  elif action in ["start", "stop", "status"]:
    let response = runCmd(@["systemctl", "--user", action, "omnitest.service"])
    stdout.write response.output
    return response.code
  else: raise newException(OmniError, "Unknown service action")

proc serve(root: string, store: Store, once: bool) =
  let lock = acquireLock(root / "locks" / "service.lock")
  defer: releaseLock(lock)
  while true:
    reapChildren()
    try: discard discoverProjects(root, store, quiet = true)
    except CatchableError as error: stderr.writeLine "Discovery: " & error.msg
    for run in listRuns(store):
      if (common.getStr(run, "status") in ["queued", "running"] or
          (getBool(run, "execution_complete") and not getBool(run, "complete"))) and
          not identityAlive(common.getStr(run, "controller_identity")):
        try: dispatchRun(root, store, run)
        except CatchableError as error: stderr.writeLine "Recovery: " & error.msg
    if getBool(loadConfig(root), "auto_publish", true):
      try: discard publishSelected(root, store, "")
      except CatchableError as error: stderr.writeLine "Publication: " & error.msg
    if once: break
    sleep(max(1, getInt(loadConfig(root), "scan_seconds", 15)) * 1000)

proc main(): int =
  let args = parseArguments(commandLineParams())
  if flag(args, "state"):
    if opt(args, "state").strip.len == 0:
      raise newException(OmniError, "Option --state requires a non-empty directory path")
    putEnv("OMNITEST_HOME", absolutePath(expandTilde(opt(args, "state"))))
  if flag(args, "version"):
    echo "omnitest " & Version
    return 0
  if flag(args, "help") or args.positional.len == 0:
    echo Help
    return 0
  validateArguments(args)
  let root = stateRoot()
  ensureState(root)
  let command = args.positional[0]
  if command == "__run": return runCampaign(root, at(args, 1, "Missing campaign id"))
  if command == "__worker": return workerMain(root, at(args, 1, "Missing worker specification"))
  let store = openStore(root)
  defer: store.close()
  case command
  of "setup":
    let config = loadConfig(root)
    if flag(args, "root"): config["roots"] = %(@[absolutePath(expandTilde(opt(args, "root")))])
    if flag(args, "secrets-file"):
      let location = opt(args, "secrets-file")
      config["secrets_file"] = %(if location.len == 0: ""
        else: absolutePath(expandTilde(location)).normalizedPath)
    if flag(args, "results-repo"):
      validateRepositoryUrl(opt(args, "results-repo"))
      config["results_repository"] = %opt(args, "results-repo")
    if flag(args, "results-branch"):
      let branch = opt(args, "results-branch")
      if branch.len == 0 or runCmd(@["git", "check-ref-format", "refs/heads/" & branch]).code != 0:
        raise newException(OmniError, "Invalid results branch")
      config["results_branch"] = %branch
    if flag(args, "interval"):
      var interval: int
      try: interval = parseInt(opt(args, "interval"))
      except ValueError: raise newException(OmniError, "Scan interval must be a positive integer")
      if interval < 1: raise newException(OmniError, "Scan interval must be positive")
      config["scan_seconds"] = %interval
    saveConfig(root, config)
    echo pretty(config)
  of "discover", "projects":
    if flag(args, "root"):
      let config = loadConfig(root)
      config["roots"] = %(@[absolutePath(expandTilde(opt(args, "root")))])
      saveConfig(root, config)
    discard discoverProjects(root, store)
    if flag(args, "json"): echo pretty(%listProjects(store))
    else:
      for project in listProjects(store):
        var line = common.getStr(project, "name") & "  " & common.getStr(project, "path")
        if project.hasKey("availability"):
          let availability = project["availability"]
          let status = common.getStr(availability, "status")
          if status.len > 0 and status != "ready":
            line.add "  [" & status & "] " & common.getStr(availability, "reason")
          elif not getBool(availability, "syncable"):
            line.add "  [offline only] " & common.getStr(availability, "reason")
        echo line
  of "add":
    let project = addProject(root, store, at(args, 1, "Usage: omnitest add <git-url> [--name alias]"), opt(args, "name"))
    echo "Registered " & common.getStr(project, "name") & " at " & common.getStr(project, "path")
  of "register":
    let project = registerPath(root, store, absolutePath(expandTilde(at(args, 1, "Usage: omnitest register <path>"))), opt(args, "name"))
    echo "Registered " & common.getStr(project, "name")
  of "init":
    let selector = at(args, 1, "Usage: omnitest init <project-or-path>")
    let project = if dirExists(expandTilde(selector)):
      registerPath(root, store, absolutePath(expandTilde(selector)), opt(args, "name"))
    else: projectByName(root, store, selector)
    let path = manifestPath(project)
    if manifestEntryExists(path):
      discard loadManifest(path)
      echo "Manifest already exists and is valid: " & path
      return 0
    writeJson(path, defaultManifest(common.getStr(project, "path"), common.getStr(project, "name")))
    echo "Created " & path & ". Review and commit it before testing."
  of "env":
    let action = at(args, 1, "Usage: omnitest env import|check <project>")
    if action notin ["import", "check"]:
      raise newException(OmniError, "Unknown environment action; use env check or env import --declared")
    let project = projectByName(root, store, at(args, 2, "Project required"))
    if action == "import":
      if not flag(args, "declared"): raise newException(OmniError, "Use --declared to import only variables named by the manifest")
      let parsed = localManifest(project)
      echo pretty(importEnvironment(root, project, parsed))
    else:
      let inspected = inspectManifest(project)
      let report = inspectEnvironment(root, project, inspected.value, inspected.info)
      echo pretty(redactDiagnostic(report, diagnosticSecrets(root, project, inspected.value)))
      if not getBool(report, "ok") or common.getStr(inspected.info, "status") == "invalid": return 2
  of "doctor":
    if args.positional.len > 1:
      let project = projectByName(root, store, args.positional[1])
      let report = diagnoseProject(root, project)
      echo pretty(report)
      if not getBool(report, "ok"): return 2
    else:
      discard discoverProjects(root, store, quiet = true)
      var report = %*{"ok": true, "projects": [],
        "scope": "Workspace inventory; project commands and version probes were not run."}
      for project in listProjects(store):
        let inspected = diagnoseProject(root, project, checkPrograms = false)
        report["projects"].add inspected
        if not getBool(inspected, "ok"): report["ok"] = %false
      echo pretty(report)
      if not getBool(report, "ok"): return 2
  of "plan":
    let project = projectByName(root, store, at(args, 1, "Project required"))
    let parsed = localManifest(project)
    let report = %*{"project": common.getStr(project, "name"), "source_sha": currentSha(project),
      "environment": checkEnvironment(root, project, parsed), "units": initialUnits(parsed), "suites": parsed["suites"]}
    # Plan output can contain user-written argv; redact imported credentials before display.
    echo pretty(redactDiagnostic(report, secretValues(root, project, parsed)))
    if not getBool(report["environment"], "ok"): return 2
  of "status":
    if args.positional.len > 1: showRun(selectRun(root, store, args.positional[1]), flag(args, "json"))
    elif flag(args, "json"):
      var reports = newJArray()
      for run in listRuns(store): reports.add runSummary(run)
      echo pretty(reports)
    else:
      for run in listRuns(store): showRun(run)
  of "run": return startProject(root, store, at(args, 1, "Project required"), args)
  of "resume":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    let id = common.getStr(run, "id")
    if getBool(run, "execution_complete") and getBool(run, "complete"):
      showRun(run, flag(args, "json"))
      return campaignExit(run)
    dispatchRun(root, store, run)
    if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
    showRun(run, flag(args, "json"))
  of "logs": logs(root, store, at(args, 1, "Campaign or project required"), flag(args, "follow"))
  of "stop":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    writeJson(root / "runs" / common.getStr(run, "id") / "stop.request", %*{"requested_at": nowIso()})
    echo "Stop requested for " & common.getStr(run, "id")
  of "report":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    echo writeReports(root, run)
  of "publish":
    return publishSelected(root, store, if args.positional.len > 1: args.positional[1] else: "")
  of "clean":
    let project = projectByName(root, store, at(args, 1, "Project required"))
    let name = common.getStr(project, "name")
    let projectLock = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
    defer: releaseLock(projectLock)
    let workerLock = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
    defer: releaseLock(workerLock)
    cleanProject(project, localManifest(project))
    echo "Cleaned declared generated paths for " & name
  of "serve": serve(root, store, flag(args, "once"))
  of "service": return serviceCommand(root, args)
  else: return startProject(root, store, command, args)
  0

when isMainModule:
  try: quit(main())
  except CatchableError as error:
    stderr.writeLine "omnitest: " & error.msg
    quit(2)
