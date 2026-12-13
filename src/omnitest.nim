import std/[os, strutils, json, tables, sets, monotimes, times, hashes]
import omnitest/[common, storage, manifest, environment, projects, publisher, runtime, selection, diagnostics]
import omnitest/[native_bindings, campaign_protocol, native_runtime, native_publication, native_projection]
import omnitest/adapters/nimagent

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
  omnitest native configure <project> --bindings <local-json>
  omnitest native configure nimagent --context-parent <historical-campaign-directory>
  omnitest <project> [--wait] [--new] [--offline] [--suite id] [--no-publish]
  omnitest run <project> [same options]
  omnitest resume <project-or-run-id> [--wait]
  omnitest status [project-or-run-id] [--json]
  omnitest logs <project-or-run-id> [--follow]
  omnitest stop <project-or-run-id>
  omnitest attach <project-or-run-id>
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
Native campaigns use --campaign <id> or the manifest default, with a durable request identity.
Native --wait returns qualification (0), completed refusal/failure (1), or interruption/block (2).
Model quality counts remain separate from harness qualification. plan never calls a model.
"""

type Arguments = object
  positional: seq[string]
  options: Table[string, string]

proc parseArguments(values: seq[string]): Arguments =
  let booleans = ["wait", "new", "offline", "no-publish", "json", "declared", "follow",
    "pending", "once", "enable", "linger", "help", "version"]
  let valued = ["state", "name", "root", "results-repo", "results-branch", "suite", "interval", "secrets-file",
    "campaign", "bindings", "context-parent", "key-file"]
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
  of "stop", "report", "clean", "attach", "__run", "__worker": minimum = 2; maximum = 2
  of "plan":
    minimum = 2; maximum = 2
    allowed.add @["campaign", "offline"]
  of "native":
    minimum = 3; maximum = 3
    allowed.add @["bindings", "context-parent", "key-file", "campaign"]
  of "__native-run": minimum = 3; maximum = 3
  of "run":
    minimum = 2; maximum = 2
    allowed.add @["wait", "new", "offline", "suite", "no-publish", "campaign"]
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
  else: allowed.add @["wait", "new", "offline", "suite", "no-publish", "campaign"]
  if args.positional.len < minimum or args.positional.len > maximum:
    raise newException(OmniError, "Wrong number of arguments for " & command & "; see omnitest --help")
  for argument in args.positional:
    if argument.strip.len == 0:
      raise newException(OmniError, "Project or campaign selector must be non-empty")
  for option in ["root", "name", "suite", "campaign", "bindings", "context-parent", "key-file"]:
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
  if run.hasKey("native"):
    result["native"] = nativeProjection(run)
    result["outcome_policy"] = %"qualified_execution"
    if run["native"].hasKey("central_index"):
      result["native"]["central_index"] = run["native"]["central_index"]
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
    if summary.hasKey("native"):
      let native = summary["native"]
      let state = native["result"]["execution"]
      let counts = native["result"]["results"]["counts"]
      echo "  native=" & common.getStr(native, "native_campaign_id", "not planned") &
        " campaign=" & common.getStr(native, "campaign") &
        " phase=" & common.getStr(state, "state", "unknown")
      if native.hasKey("origin"):
        echo "  origin=" & common.getStr(native, "origin")
      if native.hasKey("tmux"):
        echo "  tmux=" & common.getStr(native["tmux"], "session", common.getStr(native["tmux"], "session_name"))
      echo "  passed=" & $getInt(counts, "passed") & " failed=" & $getInt(counts, "failed") &
        " blocked=" & $getInt(counts, "blocked") & " indeterminate=" & $getInt(counts, "indeterminate")
    if summary.hasKey("diagnostics"):
      for entry in summary["diagnostics"]:
        echo "  " & common.getStr(entry, "unit", "campaign") & ": " & common.getStr(entry, "reason")

proc campaignExit(run: JsonNode): int =
  case common.getStr(run, "status")
  of "passed": 0
  of "failed": 1
  else: 2

proc dispatchRun(root: string, store: Store, initial: JsonNode)

proc deliberateNativePause(run: JsonNode): bool =
  if not run.hasKey("native") or getBool(run, "execution_complete"): return false
  getBool(run["native"], "user_paused") or
    (common.getStr(run, "status") == "paused" and
     not getBool(run["native"], "resume_requested"))

proc needsRecovery(run: JsonNode): bool =
  if run.hasKey("native"):
    if getBool(run, "execution_complete"): return nativePublicationPending(run)
    if deliberateNativePause(run): return false
    if not getBool(run["native"], "submitted"): return false
    return common.getStr(run, "status") in ["queued", "running", "interrupted", "planned", "prepared", "paused"]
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
    let waitingForNativeSubmission = run.hasKey("native") and
      not getBool(run["native"], "submitted") and status in ["planned", "prepared"]
    if getBool(run, "complete") and not waitingForNativeSubmission:
      if asJson: showRun(run, true)
      return campaignExit(run)
    if run.hasKey("native") and common.getStr(run, "status") in ["paused", "blocked", "interrupted"] and
        not identityAlive(common.getStr(run, "controller_identity")) and not needsRecovery(run):
      if asJson: showRun(run, true)
      return campaignExit(run)
    let identity = common.getStr(run, "controller_identity")
    if identityAlive(identity):
      absentSince = getMonoTime()
    elif (getMonoTime() - absentSince).inMilliseconds >= 1000:
      let observingExternal = run.hasKey("native") and
        common.getStr(run["native"], "origin") == "external" and
        not run["native"].hasKey("tmux")
      if not observingExternal:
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
  if initial.hasKey("native"):
    if getBool(initial, "execution_complete"):
      if nativePublicationPending(initial): finishNativePublication(root, store, initial)
      return
    discard startNativeDetached(root, id)
    return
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

proc observeNative(root: string, run: JsonNode): JsonNode =
  result = run
  if not run.hasKey("native") or common.getStr(run["native"], "native_campaign_id").len == 0: return
  result = run.copy()
  try:
    let response = callNativeAdapter(root, run, "status", 30)
    if response["data"].hasKey("status"):
      result["native"]["status"] = response["data"]["status"]
  except NativeProtocolError as error:
    result["reason"] = %("Native observation unavailable (" & error.code & "); stored state is preserved")

proc nativeSelection(root: string, store: Store, project: JsonNode,
                     args: Arguments): JsonNode =
  let projectName = common.getStr(project, "name")
  # A submitted native request is recovered from its frozen record before any
  # fetch or manifest read. New revisions cannot change an active campaign.
  for previous in listRuns(store, projectName):
    if not previous.hasKey("native"): continue
    let campaign = previous["native"]["campaign"]
    if flag(args, "campaign") and opt(args, "campaign") != common.getStr(campaign, "id"): continue
    if not getBool(previous, "execution_complete"):
      if flag(args, "suite"):
        raise newException(OmniError, "Use --campaign to select a native campaign")
      if flag(args, "new"):
        raise newException(OmniError, "A native request already exists; --new cannot abandon it or allocate a new budget")
      return previous
  let inspected = inspectManifest(project)
  if inspected.value == nil or inspected.value.kind != JObject or not isNativeManifest(inspected.value):
    return newJNull()
  if flag(args, "suite"):
    raise newException(OmniError, "Use --campaign to select a native campaign")
  let requested = selectedNativeCampaign(inspected.value, opt(args, "campaign"))
  var lock = -1.cint
  let deadline = getMonoTime() + initDuration(seconds = 30)
  while lock < 0:
    try:
      lock = acquireLock(root / "locks" / ("project-" & digest(projectName) & ".lock"))
    except LockBusyError:
      let existing = getNativeRun(store, projectName, common.getStr(requested, "request_id"))
      if existing.kind != JNull:
        if flag(args, "new"):
          raise newException(OmniError, "This native request already exists; --new cannot duplicate it")
        return existing
      if getMonoTime() >= deadline:
        raise newException(LockBusyError, "Project preparation is still owned by another command; inspect omnitest status")
      sleep(50)
  defer: releaseLock(lock)
  let reserved = getNativeRun(store, projectName, common.getStr(requested, "request_id"))
  if reserved.kind != JNull:
    if flag(args, "new"):
      raise newException(OmniError, "This native request already exists; --new cannot duplicate it")
    return reserved
  var parsed = inspected.value
  var sha: string
  let preserveOperator = not flag(args, "offline") and
    guardNimagentDiscoverySync(root, project, parsed)
  if flag(args, "offline") or preserveOperator:
    let executionLock = acquireLock(root / "locks" / ("worker-" & digest(projectName) & ".lock"))
    defer: releaseLock(executionLock)
    sha = currentSha(project)
    let dirty = runCmd(@["git", "status", "--porcelain", "--untracked-files=no"], common.getStr(project, "path"))
    if dirty.code != 0 or dirty.output.strip.len != 0:
      raise newException(OmniError, "Tracked local changes must be committed before a native plan")
  else:
    let source = syncProject(root, project, lockHeld = true)
    parsed = source.manifest
    sha = source.sha
  if not isNativeManifest(parsed):
    raise newException(OmniError, "The synchronized manifest no longer selects a native campaign; inspect the project")
  let campaign = selectedNativeCampaign(parsed, opt(args, "campaign"))
  let existing = getNativeRun(store, projectName, common.getStr(campaign, "request_id"))
  if existing.kind != JNull:
    if flag(args, "new"):
      raise newException(OmniError, "This native request already exists; select a new explicitly authorized request_id")
    return existing
  if flag(args, "no-publish") or common.getStr(campaign, "publication") == "disabled":
    parsed["publication"] = %*{"enabled": false}
  let bindings = loadNativeBindings(root, project, campaign)
  result = createNativeRun(root, store, project, parsed, campaign, sha, bindings)
  result["offline"] = %flag(args, "offline")
  putRun(store, result)

proc applyNativeOptions(root: string, store: Store, selected: JsonNode,
                        args: Arguments): JsonNode =
  result = selected
  if flag(args, "suite"):
    raise newException(OmniError, "Use --campaign to select a native campaign")
  if not flag(args, "no-publish"): return
  if not getBool(selected["manifest"]["publication"], "enabled", true): return
  let lock = acquireLock(root / "locks" / ("project-" & digest(common.getStr(selected, "project")) & ".lock"))
  defer: releaseLock(lock)
  result = getRun(store, common.getStr(selected, "id"))
  if not getBool(result["manifest"]["publication"], "enabled", true): return
  let native = result["native"]
  let state = if native.hasKey("status") and native["status"].hasKey("execution"):
    common.getStr(native["status"]["execution"], "state") else: ""
  if getBool(native, "submitted") or state notin ["", "planned", "prepared"]:
    raise newException(OmniError, "Publication policy is already fixed for this submitted native request; --no-publish cannot change it retroactively")
  # A local permission can be narrowed before first submission. The frozen
  # native plan, financial identity and predecessor remain exactly the same.
  result["manifest"]["publication"] = %*{"enabled": false}
  result["manifest_digest"] = %digest($result["manifest"])
  putRun(store, result)

proc startSelectedNative(root: string, store: Store, selected: JsonNode, args: Arguments): int =
  let native = applyNativeOptions(root, store, selected, args)
  let id = common.getStr(native, "id")
  if deliberateNativePause(native):
    showRun(observeNative(root, native), flag(args, "json"))
    if not flag(args, "json"): echo "Paused deliberately; use omnitest resume " & id
    return 2
  if getBool(native, "execution_complete"):
    if nativePublicationPending(native): finishNativePublication(root, store, native)
    showRun(observeNative(root, native), flag(args, "json"))
    if not flag(args, "json"): echo "Native request already completed; no tests were repeated."
    return campaignExit(native)
  try: dispatchRun(root, store, native)
  except LockBusyError:
    # Another submission may still be handing off this same reserved request.
    # Waiting observes its controller; it cannot allocate a second native run.
    if not flag(args, "wait"):
      showRun(observeNative(root, getRun(store, id)), flag(args, "json"))
      return 0
  if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
  let current = getRun(store, id)
  showRun(observeNative(root, current), flag(args, "json"))
  if common.getStr(current, "status") in ["paused", "blocked", "failed"]: return campaignExit(current)
  0

proc startProject(root: string, store: Store, name: string, args: Arguments): int =
  let project = projectByName(root, store, name)
  let projectName = common.getStr(project, "name")
  let native = nativeSelection(root, store, project, args)
  if native.kind != JNull: return startSelectedNative(root, store, native, args)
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
          let inspected = inspectManifest(project)
          if guardNimagentDiscoverySync(root, project, inspected.value):
            raise newException(OmniError,
              "This checkout is the historical native operator and was preserved; configure a separate existing checkout with the native manifest for discovery before launching")
          let prepared = syncProject(root, project, lockHeld = true)
          parsed = prepared.manifest
          sha = prepared.sha
        if flag(args, "no-publish"):
          parsed["publication"] = %*{"enabled": false}
        if isNativeManifest(parsed):
          if flag(args, "suite"):
            raise newException(OmniError, "The synchronized project uses native campaigns; select one with --campaign")
          let campaign = selectedNativeCampaign(parsed, opt(args, "campaign"))
          chosen = getNativeRun(store, projectName, common.getStr(campaign, "request_id"))
          if chosen.kind != JNull and flag(args, "new"):
            raise newException(OmniError, "This native request already exists; --new cannot duplicate it")
          if chosen.kind == JNull:
            if common.getStr(campaign, "publication") == "disabled": parsed["publication"] = %*{"enabled": false}
            chosen = createNativeRun(root, store, project, parsed, campaign, sha,
              loadNativeBindings(root, project, campaign))
        else:
          if flag(args, "campaign"):
            raise newException(OmniError, "This project has no native campaigns; use --suite for Nim/pytest units")
          if flag(args, "suite"): selectSuite(parsed, opt(args, "suite"))
          discard buildEnvironment(root, project, parsed)
          chosen = createRun(root, store, project, parsed, sha)
        chosen["offline"] = %flag(args, "offline")
        putRun(store, chosen)
        if flag(args, "new") and not chosen.hasKey("native"):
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
  if chosen.hasKey("native"): return startSelectedNative(root, store, chosen, args)
  let id = common.getStr(chosen, "id")
  dispatchRun(root, store, chosen)
  if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
  showRun(chosen, flag(args, "json"))
  0

proc publishSelected(root: string, store: Store, selector: string): int =
  let records = if selector.len == 0: listRuns(store) else: @[selectRun(root, store, selector)]
  for run in records:
    if not getBool(run, "execution_complete"): continue
    if run.hasKey("native"):
      if nativePublicationPending(run): finishNativePublication(root, store, run, explicit = true)
      showRun(run)
      if nativePublicationPending(run): result = 2
      continue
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
    if run.hasKey("native"):
      # Delegation means the controller cannot mask a historical raw log after
      # a key rotation. Stream only the adapter's typed public observation.
      let viewed = observeNative(root, run)
      let data = pretty(nativeProjection(viewed))
      let signature = hash(data)
      if offsets.getOrDefault("native-view", low(int)) != int(signature):
        echo data
        offsets["native-view"] = int(signature)
      if not follow or getBool(run, "execution_complete") or
          common.getStr(run, "status") in ["paused", "blocked", "interrupted"]: break
      sleep(500)
      continue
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
      if run.hasKey("native"):
        if getBool(run["native"], "submitted") and needsRecovery(run) and
            not identityAlive(common.getStr(run, "controller_identity")):
          try: dispatchRun(root, store, run)
          except LockBusyError: discard
          except CatchableError as error: stderr.writeLine "Native recovery: " & error.msg
        continue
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
  if command == "__native-run":
    var generation: int
    try: generation = parseInt(at(args, 2, "Missing native launch generation"))
    except ValueError: raise newException(OmniError, "Invalid native launch generation")
    if generation < 1: raise newException(OmniError, "Invalid native launch generation")
    return runNativeCampaign(root, at(args, 1, "Missing native campaign id"), generation)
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
  of "native":
    if args.positional[1] != "configure":
      raise newException(OmniError, "Usage: omnitest native configure <project> --bindings <local-json>")
    let project = projectByName(root, store, args.positional[2])
    if flag(args, "bindings") == flag(args, "context-parent"):
      raise newException(OmniError, "Specify exactly one local bindings file or --context-parent for the approved NimAgent context migration")
    if flag(args, "bindings"):
      if flag(args, "key-file") or flag(args, "campaign"):
        raise newException(OmniError, "--bindings imports the local file as supplied; key and campaign overrides are not accepted")
      echo pretty(configureNativeBindings(root, project, absolutePath(expandTilde(opt(args, "bindings")))))
    else:
      echo pretty(configureNimagentContext(root, project, localManifest(project),
        absolutePath(expandTilde(opt(args, "context-parent"))), opt(args, "key-file"), opt(args, "campaign")))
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
    let native = nativeSelection(root, store, project, args)
    if native.kind != JNull:
      let planned = if common.getStr(native["native"], "native_campaign_id").len > 0:
        native else: planNativeCampaign(root, common.getStr(native, "id"))
      showRun(observeNative(root, planned), true)
      return if common.getStr(planned, "status") == "blocked": 2 else: 0
    let parsed = localManifest(project)
    let report = %*{"project": common.getStr(project, "name"), "source_sha": currentSha(project),
      "environment": checkEnvironment(root, project, parsed), "units": initialUnits(parsed), "suites": parsed["suites"]}
    # Plan output can contain user-written argv; redact imported credentials before display.
    echo pretty(redactDiagnostic(report, secretValues(root, project, parsed)))
    if not getBool(report["environment"], "ok"): return 2
  of "status":
    if args.positional.len > 1: showRun(observeNative(root, selectRun(root, store, args.positional[1])), flag(args, "json"))
    elif flag(args, "json"):
      var reports = newJArray()
      for run in listRuns(store): reports.add runSummary(observeNative(root, run))
      echo pretty(reports)
    else:
      for run in listRuns(store): showRun(observeNative(root, run))
  of "run": return startProject(root, store, at(args, 1, "Project required"), args)
  of "resume":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    let id = common.getStr(run, "id")
    if run.hasKey("native"):
      if getBool(run, "execution_complete"):
        if nativePublicationPending(run): finishNativePublication(root, store, run)
        showRun(observeNative(root, run), flag(args, "json"))
        return campaignExit(run)
      discard startNativeDetached(root, id, explicitResume = true)
      if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
      showRun(observeNative(root, getRun(store, id)), flag(args, "json"))
      return 0
    if getBool(run, "execution_complete") and getBool(run, "complete"):
      showRun(run, flag(args, "json"))
      return campaignExit(run)
    dispatchRun(root, store, run)
    if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
    showRun(run, flag(args, "json"))
  of "logs": logs(root, store, at(args, 1, "Campaign or project required"), flag(args, "follow"))
  of "stop":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    if run.hasKey("native"):
      return stopNativeCampaign(root, common.getStr(run, "id"))
    writeJson(root / "runs" / common.getStr(run, "id") / "stop.request", %*{"requested_at": nowIso()})
    echo "Stop requested for " & common.getStr(run, "id")
  of "attach":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    if not run.hasKey("native"):
      raise newException(OmniError, "This campaign uses detached processes; inspect omnitest logs")
    return attachNativeCampaign(root, common.getStr(run, "id"))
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
