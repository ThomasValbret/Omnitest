import std/termios
from posix import TPollfd, POLLIN, poll, read
import omnitest/[cards, github, selfupdate, plans, updates]
from std/terminal import isatty
import std/[os, strutils, json, tables, sets, monotimes, times, hashes]
import omnitest/[common, storage, manifest, environment, projects, publisher, runtime, selection, diagnostics]
import omnitest/[native_bindings, campaign_protocol, native_runtime, native_publication, native_projection]
import omnitest/[performance, capacity]
import omnitest/adapters/nimagent

const Version = OmnitestVersion
const AgentGuide = staticRead("../AGENTS.md")
const Help = """
Omnitest — durable test campaigns for Nim and Python

  omnitest --guide [--json]  Offline guide for agents and project maintainers
  omnitest update [project | --all] [--check] [--json]
  omnitest setup --root /home/work --results-repo <git-url> [--results-branch results]
  omnitest setup --secrets-file /home/work/.sec/.yek
  omnitest discover [--offline] [--root <directory>] [--all] | projects [--all] | list [--all]
  omnitest config <project> [key value]
    path <checkout>             Rebind an existing registration (no move or clone).
    secrets_section <name|unset>  Select a local credential section.
    proof_depth <1|2|3|max|unset> Select local public evidence depth (default 1).
    parallelism <1..64|unset>  Ordinary test width (default 1).
    model_parallelism <1..64|unset>  Model worker ceiling for approved recipes.
  omnitest set <root|suffixes|add_suffix|remove_suffix|secrets_file|card_branch|results_repo|results_branch|auto_publish|interval|max_parallelism|max_model_parallelism|resource_limit> <value>
  omnitest lease RESOURCE [--check | --wait-seconds N]  Hold one named resource until stdin closes.
  omnitest init <git-url|name|path> [--parent <directory> | --dest <directory>] [--name alias]
  omnitest prepare <project> [--recipe name|file] [--budget-usd amount] [--number N] [--key-file path]
  omnitest run <project> --approve-plan <sha256> [--wait] [--no-publish]
  omnitest run [project] [--latest] [--wait] [--offline] [--no-publish] [--provider name]
  omnitest ps [--json] | view <session|all> [--follow | -f]
  omnitest add <git-url> [--name alias]
  omnitest register <path> [--name alias]
  omnitest env import <project> --declared
  omnitest env check <project>
  omnitest plan <project> | doctor [project]
  omnitest native configure <project> --bindings <local-json>
  omnitest native configure nimagent --context-parent <historical-campaign-directory>
  omnitest <project> [--wait] [--new] [--offline] [--suite id] [--no-publish]
  omnitest run <project> [same manifest options, or --campaign id]
  omnitest resume <project-or-run-id> [--wait]
  omnitest resume [project] <card-number> --approve [--wait] [--no-publish]
  omnitest resume [project] <card-number> --cancel
  omnitest unlock <project> <card-number> [--terminate-pid PID] [--json]
  omnitest status [project-or-run-id] [--json]
  omnitest logs <project-or-run-id> [--follow]
  omnitest stop <project-or-run-id>
  omnitest abandon <run-id>       Seal a stopped ordinary campaign, no replay.
  omnitest attach <project-or-run-id>
  omnitest report <project-or-run-id>
  omnitest performance <project-or-run-id> [--json]
  omnitest publish [project-or-run-id] [--pending]
  omnitest clean <project>
  omnitest serve [--once]
  omnitest service install [--enable] [--linger]
  omnitest service start | stop | status

Global: --state <directory> (or OMNITEST_HOME), --json, --help, --version.
The default command detaches execution from the terminal. --wait returns the test result.
Cards use private tmux sessions. Results branches can be created without changing HEAD.
Both discover and projects rescan existing repositories. --root saves the workspace root.
Use --all with discover, projects or list to include auxiliary and missing checkouts.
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
    "latest", "pending", "once", "enable", "linger", "help", "version", "check", "all", "guide",
    "approve", "cancel"]
  let valued = ["state", "name", "root", "results-repo", "results-branch", "suite", "interval", "secrets-file",
    "campaign", "bindings", "context-parent", "key-file", "parent", "dest", "installation", "card-results", "provider",
    "recipe", "budget-usd", "number", "approve-plan", "wait-seconds", "terminate-pid"]
  var i = 0
  while i < values.len:
    let item = values[i]
    if item in ["-h", "--help"]: result.options["help"] = "true"
    elif item == "-f": result.options["follow"] = "true"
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
  of "update":
    allowed.add @["check", "all"]
    if not flag(args, "all"): maximum = 2
  of "setup": allowed.add @["root", "results-repo", "results-branch", "interval", "secrets-file", "installation", "card-results"]
  of "ps": discard
  of "list": allowed.add "all"
  of "set": minimum = 3; maximum = 3
  of "lease":
    minimum = 2; maximum = 2
    allowed.add @["check","wait-seconds"]
    if flag(args,"check") and flag(args,"wait-seconds"):
      raise newException(OmniError,"Use --check or --wait-seconds, not both")
  of "config":
    minimum = 2; maximum = 4
    if args.positional.len == 3: raise newException(OmniError, "Usage: omnitest config projet [paramètre valeur]")
  of "discover", "projects":
    allowed.add @["root", "all"]
    if command == "discover": allowed.add "offline"
  of "add", "register", "init":
    minimum = 2; maximum = 2
    allowed.add "name"
    if command == "init": allowed.add @["parent", "dest"]
  of "env":
    minimum = 3; maximum = 3
    if args.positional.len > 1 and args.positional[1] == "import": allowed.add "declared"
  of "doctor", "status", "publish":
    maximum = 2
    if command == "publish": allowed.add "pending"
  of "stop", "abandon", "report", "performance", "clean", "attach", "__run", "__worker": minimum = 2; maximum = 2
  of "plan":
    minimum = 2; maximum = 2
    allowed.add @["campaign", "offline"]
  of "native":
    minimum = 3; maximum = 3
    allowed.add @["bindings", "context-parent", "key-file", "campaign"]
  of "__native-run": minimum = 3; maximum = 3
  of "prepare":
    minimum = 2; maximum = 2
    allowed.add @["recipe", "budget-usd", "number", "key-file"]
  of "run":
    maximum = 2
    allowed.add @["wait", "no-publish"]
    if flag(args, "approve-plan"):
      minimum = 2
      allowed.add "approve-plan"
    else:
      allowed.add @["latest", "provider", "new", "offline", "suite", "campaign"]
  of "resume":
    minimum = 2; maximum = 2
    if flag(args, "approve") or flag(args, "cancel"):
      maximum = 3
      if flag(args, "approve") and flag(args, "cancel"):
        raise newException(OmniError, "Choisissez --approve ou --cancel, pas les deux.")
      if flag(args, "approve"): allowed.add @["approve", "wait", "no-publish"]
      else: allowed.add "cancel"
    else: allowed.add "wait"
  of "unlock":
    minimum = 3; maximum = 3
    allowed.add "terminate-pid"
  of "logs", "view":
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
  for option in ["root", "name", "parent", "dest", "provider", "installation", "card-results", "suite", "campaign", "bindings", "context-parent", "key-file", "recipe", "budget-usd", "number", "approve-plan", "wait-seconds", "terminate-pid"]:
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
  result["execution_complete"] = %getBool(run, "execution_complete")
  if getBool(run, "abandoned"): result["abandoned"] = %true
  for key in ["parallelism","model_parallelism"]:
    if run.hasKey(key): result[key] = run[key]
  if run.hasKey("card"):
    if run.hasKey("project_record"): result["project"] = %projectLabel(run["project_record"])
    result["session"] = run["card"]["session"]
    result["card_number"] = run["card"]["number"]
    if getBool(run["card"],"independent"): result["independent"] = %true
    if run["card"].hasKey("after_all"): result["after_all"] = run["card"]["after_all"]
    if run["card"].hasKey("test_branch"): result["test_branch"] = run["card"]["test_branch"]
    if run["card"].hasKey("plan_sha256"): result["plan_sha256"] = run["card"]["plan_sha256"]
    result["test_dir"] = run["path"]
    result["stop_on_error"] = %getBool(run["card"], "stop_on_error")
    if errorCard(run).kind == JObject:
      result["error_card"] = %(stateRoot() / "runs" / common.getStr(run, "id") / "reports/errorcard.json")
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
    if getBool(summary, "abandoned"): line.add " (abandoned)"
    if summary.hasKey("session"): line.add "  tmux=" & common.getStr(summary, "session")
    if summary.hasKey("publication"): line.add "  publication=" & common.getStr(summary["publication"], "status", "pending")
    echo line
    if summary.hasKey("error_card"): echo "  Fiche d’erreur " & common.getStr(summary, "error_card")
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

proc dispatchRun(root: string, store: Store, initial: JsonNode, explicitResume = false)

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

proc waitCampaign(root: string, store: Store, id: string, asJson: bool, silent = false): int =
  var previous = ""
  var absentSince = getMonoTime()
  var restarts = 0
  while true:
    let run = getRun(store, id)
    if run.kind == JNull: raise newException(OmniError, "Campaign vanished from state")
    let status = common.getStr(run, "status")
    if status != previous and not asJson and not silent:
      showRun(run)
      previous = status
    let waitingForNativeSubmission = run.hasKey("native") and
      not getBool(run["native"], "submitted") and status in ["planned", "prepared"]
    if getBool(run, "complete") and not waitingForNativeSubmission:
      if asJson and not silent: showRun(run, true)
      return campaignExit(run)
    if run.hasKey("native") and common.getStr(run, "status") in ["paused", "blocked", "interrupted"] and
        not identityAlive(common.getStr(run, "controller_identity")) and not needsRecovery(run):
      if asJson and not silent: showRun(run, true)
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

proc dispatchRun(root: string, store: Store, initial: JsonNode, explicitResume = false) =
  let id = common.getStr(initial, "id")
  if not cardReady(store, initial): raise newException(LockBusyError, "Fiche précédente en cours.")
  if initial.hasKey("native"):
    if getBool(initial, "execution_complete"):
      if nativePublicationPending(initial): finishNativePublication(root, store, initial)
      return
    discard startNativeDetached(root, id)
    return
  let name = common.getStr(initial,"project")
  let key = if initial.hasKey("project_record"): campaignLockKey(initial["project_record"])
    else: name
  if identityAlive(common.getStr(initial, "controller_identity")): return
  # The submission mutex still fences the short plan-batch transaction. An
  # isolated campaign never holds this mutex during its actual execution.
  let submission = if key != name:
    acquireLock(root / "locks" / ("project-" & digest(name) & ".lock")) else: -1.cint
  defer: releaseLock(submission)
  let lock = acquireLock(root / "locks" / ("project-" & digest(key) & ".lock"))
  try:
    let current = getRun(store, id)
    if not cardReady(store,current): raise newException(LockBusyError,"Fiche précédente en cours.")
    if getBool(current, "execution_complete") and getBool(current, "complete"): return
    if identityAlive(common.getStr(current, "controller_identity")): return
    if current.hasKey("card") and current["card"].hasKey("plan_sha256") and
        common.getStr(current, "status") == "interrupted":
      let approval = current["project_record"]["card_inputs"]["approval"]
      if not explicitResume or not getBool(approval, "resumable"):
        raise newException(OmniError, "Ce plan interrompu exige une reprise explicite et une recette compatible.")
      if canonicalPlanHash(safePath(common.getStr(approval, "output"), "plan.json")) != common.getStr(approval, "plan_sha256"):
        raise newException(OmniError, "Le plan a changé. Reprise refusée.")
      for unit in current["units"]:
        if common.getStr(unit, "status") == "interrupted": unit["status"] = %"pending"
      if current.hasKey("reason"): current.delete("reason")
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

proc pendingManifest(store: Store, name: string, beforeScan = false): JsonNode =
  # Cards have a separate queue. They must neither mask nor be resumed as
  # the previous manifest campaign, even when both use the same project.
  for previous in listRuns(store, name):
    if previous.hasKey("card"): continue
    if previous.hasKey("native") and not getBool(previous, "execution_complete"):
      # Only nativeSelection can choose the requested native campaign.
      if beforeScan: return previous
      break
    if needsRecovery(previous): return previous
    break
  newJNull()

proc startProject(root: string, store: Store, name: string, args: Arguments): int =
  let project = projectByName(root, store, name)
  let projectName = common.getStr(project, "name")
  let native = nativeSelection(root, store, project, args)
  if native.kind != JNull: return startSelectedNative(root, store, native, args)
  var chosen = if flag(args, "new"): newJNull() else: pendingManifest(store, projectName)
  if chosen.kind == JNull:
    let lock = acquireLock(root / "locks" / ("project-" & digest(projectName) & ".lock"))
    try:
      # Recheck under the project lock to serialize concurrent submissions.
      if not flag(args, "new"): chosen = pendingManifest(store, projectName)
      if chosen.kind == JNull:
        for item in listRuns(store, projectName):
          if item.hasKey("card") and common.getStr(item, "status") in ["queued", "running"]:
            raise newException(OmniError, "Une fiche est en cours. Consultez omnitest ps avant de lancer une campagne.")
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
            if not oldRun.hasKey("card") and common.getStr(oldRun, "id") != common.getStr(chosen, "id") and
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

proc retryGithub(root: string, store: Store, run: JsonNode) =
  if not run.hasKey("card") or not getBool(run["publication"], "auth_required"): return
  if promptGithub(common.getStr(run["card"], "results_repository")):
    run["publication"] = publishRun(root, run)
    putRun(store, run)

proc runCards(root: string, store: Store, args: Arguments): int =
  let single = args.positional.len == 2
  if flag(args, "suite") or flag(args, "campaign") or flag(args, "new"):
    if not single: raise newException(OmniError, "Préciser le projet pour --suite, --campaign ou --new.")
    return startProject(root, store, args.positional[1], args)
  let projects = if single: @[projectByName(root, store, args.positional[1])] else: projectInventory(store)
  let allowManifest = single and not flag(args, "latest") and not flag(args, "provider")
  var runs: seq[JsonNode]
  let asJson = flag(args, "json")
  for project in projects:
    let name = common.getStr(project, "name")
    let label = projectLabel(project)
    if flag(args, "approve-plan"):
      let run = approvePlan(root, store, project, opt(args, "approve-plan"), not flag(args, "no-publish"))
      dispatchRun(root, store, run)
      runs.add run
      continue
    try:
      let drafts = listPlans(root, store, name)
      var awaiting = false
      for draft in drafts:
        if common.getStr(draft, "status") == "awaiting_approval": awaiting = true
      # Recover existing campaigns before any network access.
      if allowManifest and not awaiting and pendingManifest(store, name, beforeScan = true).kind != JNull:
        return startProject(root, store, name, args)
      let approvalHint = "Plan en attente. Consulter omnitest config " & label &
        " puis utiliser omnitest resume " & label & " NUMERO --approve ou --cancel."
      let scan = scanCards(root, project, flag(args, "offline"))
      var hasRecipe = false
      for card in scan.cards:
        if card.fields.hasKey("recipe"): hasRecipe = true
      if awaiting and single and flag(args, "latest") and not hasRecipe:
        raise newException(OmniError, approvalHint)
      for draft in drafts:
        for card in scan.cards:
          if not card.fields.hasKey("recipe") and getInt(card.fields, "number") == getInt(draft, "number"):
            raise newException(OmniError, "Numéro de fiche réservé par un plan. Choisissez un autre numéro.")
      if scan.cards.len == 0 and scan.errors.len == 0:
        if single and awaiting: raise newException(OmniError, approvalHint)
        if single and drafts.len > 0:
          raise newException(OmniError, "Aucune fiche ordinaire. Consulter omnitest config " & label &
            " pour les plans ou utiliser omnitest " & label & " pour le manifeste.")
        # The first manifest may have been committed upstream since registration.
        if allowManifest and not getBool(project, "local") and
            (manifestEntryExists(manifestPath(project)) or
             (not flag(args, "offline") and common.getStr(project, "remote").len > 0)):
          return startProject(root, store, name, args)
        if single:
          raise newException(OmniError, "Aucune fiche. Ajouter omnicard.json ou testcard.md à la racine du projet.")
        if not asJson: echo label & " — aucune fiche."
        continue
      let publish = not flag(args, "no-publish")
      var launch: PlanLauncher
      if single and hasRecipe and not asJson and not flag(args, "offline") and
          not flag(args, "provider") and stdin.isatty and stderr.isatty:
        launch = interactivePlan(root, store, project, publish)
      let batch = queueCards(root, store, project, scan, flag(args, "latest"), flag(args, "offline"),
        publish, opt(args, "provider"), launch)
      if batch.failed: result = 2
      if batch.runs.len == 0:
        if not asJson and not batch.failed: echo label & " — aucune fiche à exécuter."
        continue
      for run in batch.runs:
        if common.getStr(run, "id") notin batch.started and cardReady(store,run):
          dispatchRun(root,store,run)
      runs.add batch.runs
    except CatchableError as error:
      stderr.writeLine(label & " — " & error.msg)
      result = 2
  var summaries = newJArray()
  for run in runs:
    let id = common.getStr(run, "id")
    if flag(args, "wait"):
      try:
        result = max(result, waitCampaign(root, store, id, asJson, silent = true))
      except CatchableError as error:
        stderr.writeLine(error.msg)
        result = 2
    let current = getRun(store, id)
    if flag(args, "wait"): retryGithub(root, store, current)
    if flag(args, "wait") and common.getStr(current["publication"], "status") in ["blocked", "pending"]:
      stderr.writeLine(id & " — " & common.getStr(current["publication"], "reason") & " (omnitest publish " & id & ")")
      result = 2
    if asJson: summaries.add runSummary(current)
    else: showRun(current)
  if asJson: echo pretty(summaries)
  elif projects.len == 0: echo "Aucun projet enregistré. Utiliser omnitest discover ou omnitest init."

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
    retryGithub(root, store, updated)
    showRun(updated)
    if common.getStr(updated["publication"], "status") notin ["published", "disabled"]: result = 2

proc readLogs(root: string, store: Store, run: JsonNode,
              offsets: var Table[string, int], label: string): bool =
  let id = common.getStr(run, "id")
  if run.hasKey("native"):
    let data = pretty(nativeProjection(observeNative(root, run)))
    let signature = int(hash(data))
    if offsets.getOrDefault(id, low(int)) != signature:
      echo label & data
      offsets[id] = signature
    return getBool(run, "execution_complete") or
      common.getStr(run, "status") in ["paused", "blocked", "interrupted"]
  var secrets: seq[string]
  if not run.hasKey("card") or not getBool(run["card"], "masked_logs"):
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
    secrets = snapshot.secrets
  result = getBool(run, "complete") or
    (not run.hasKey("card") and common.getStr(run, "status") in ["passed", "failed", "blocked", "interrupted"])
  for unit in run["units"]:
    if not unit.hasKey("attempts"): continue
    for attempt in unit["attempts"]:
      let path = common.getStr(attempt, "log_path")
      if path.len == 0 or not fileExists(path): continue
      let offset = offsets.getOrDefault(path, 0)
      if getFileSize(path) <= offset: continue
      let file = open(path, fmRead)
      defer: file.close()
      file.setFilePos(offset)
      let chunk = safeLogPrefix(file.readAll(), secrets, result or
        common.getStr(attempt, "status") notin ["running", "dispatching"])
      if chunk.consumed > 0:
        stdout.write label & chunk.text
        stdout.flushFile()
        offsets[path] = offset + chunk.consumed

proc logs(root: string, store: Store, selector: string, follow, all: bool) =
  var offsets = initTable[string, int]()
  var ids: seq[string]
  if all:
    for run in listRuns(store): ids.add common.getStr(run, "id")
  else: ids.add common.getStr(selectRun(root, store, selector), "id")
  var saved: Termios
  let keyboard = follow and tcGetAttr(0, addr saved) == 0
  if keyboard:
    var mode = saved
    mode.c_lflag = mode.c_lflag and not Cflag(ECHO or ICANON or ISIG)
    discard tcSetAttr(0, TCSANOW, addr mode)
  defer:
    if keyboard: discard tcSetAttr(0, TCSANOW, addr saved)
  var statuses = initTable[string, string]()
  while true:
    var active = false
    for id in ids:
      let run = getRun(store, id)
      let session = if run.hasKey("card"): common.getStr(run["card"], "session") else: id
      let label = if all: "[" & session & "] " else: ""
      if all and statuses.getOrDefault(id) != common.getStr(run, "status"):
        showRun(run)
        statuses[id] = common.getStr(run, "status")
      try:
        if not readLogs(root, store, run, offsets, label): active = true
      except CatchableError as error:
        if not all: raise
        stderr.writeLine(label & error.msg)
    if not follow or not active: break
    if keyboard:
      var descriptor = TPollfd(fd: 0, events: POLLIN)
      if poll(addr descriptor, 1, 200) > 0:
        var key: char
        discard read(0, addr key, 1)
        break
    else: sleep(200)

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
      if not cardReady(store, run): continue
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
  if flag(args, "guide"):
    if args.positional.len > 0:
      raise newException(OmniError, "Utilisation — omnitest --guide [--json]")
    if flag(args, "json"): echo $(%*{"version": Version, "guide": AgentGuide})
    else: stdout.write(AgentGuide)
    return 0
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
  let command = args.positional[0]
  if command == "update" and args.positional.len == 1 and not flag(args, "all"):
    updateOmnitest(flag(args, "check"), flag(args, "json"))
    return 0
  let root = stateRoot()
  ensureState(root)
  if command == "lease":
    let resource = args.positional[1]
    let cap = resourceCapacity(root,resource)
    if flag(args,"check"):
      echo $(%*{"resource":resource,"capacity":cap})
      return 0
    var seconds: int
    try: seconds = parseInt(opt(args,"wait-seconds","0"))
    except ValueError: raise newException(OmniError,"Invalid lease wait seconds")
    if seconds notin 0..300: raise newException(OmniError,"Invalid lease wait seconds")
    let deadline = getMonoTime() + initDuration(seconds=seconds)
    var slots: seq[cint]
    while slots.len == 0:
      slots = tryResourceSlot(root,resource)
      if slots.len > 0: break
      if getMonoTime() >= deadline: return 75
      sleep(50)
    defer: releaseSlots(slots)
    echo "granted"
    stdout.flushFile()
    # A caller holds the write end of the pipe. EOF releases even after
    # caller death; no credential, provider or test-specific logic.
    var line: string
    while stdin.readLine(line): discard
    return 0
  if command == "__run":
    let id = args.positional[1]
    result = runCampaign(root, id)
    let queue = openStore(root)
    defer: queue.close()
    let done = getRun(queue, id)
    if done.hasKey("card") and getBool(done, "complete"):
      for pending in listRuns(queue, common.getStr(done, "project")):
        if pending.hasKey("card") and id in cardPredecessors(pending) and
            common.getStr(pending, "status") == "queued" and cardReady(queue,pending):
          try: dispatchRun(root, queue, pending)
          except LockBusyError: discard
    return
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
  of "update":
    let projects = if flag(args, "all"): projectInventory(store)
      else: @[projectByName(root, store, args.positional[1], refresh = false)]
    let reports = newJArray()
    let installation = common.getStr(loadConfig(root), "installation", installationRoot())
    var code = 0
    for project in projects:
      let name = projectLabel(project)
      if common.getStr(project, "path") in [sourceRoot(), installation]:
        if flag(args, "all"): continue
        raise newException(OmniError, "Utilisez omnitest update sans nom pour mettre Omnitest à jour.")
      var item: JsonNode
      try:
        item = updateRegistered(root, store, project, flag(args, "check"))
        item["project"] = %name
      except CatchableError as error:
        item = %*{"project": name, "status": "blocked", "reason": error.msg}
        code = 2
      reports.add item
      if not flag(args, "json"):
        let message = case common.getStr(item, "status")
          of "updated": "mis à jour"
          of "available": "mise à jour disponible"
          of "up_to_date": "à jour"
          of "local": "local, aucune mise à jour distante"
          else: common.getStr(item, "reason")
        echo name & " — " & message
    if flag(args, "json"):
      echo pretty(if flag(args, "all"): reports else: reports[0])
    elif reports.len == 0: echo "Aucun projet enregistré. Utilisez omnitest discover."
    return code
  of "setup":
    let config = loadConfig(root)
    if flag(args, "root"): config["roots"] = %(@[absolutePath(expandTilde(opt(args, "root")))])
    if flag(args, "installation"): config["installation"] = %absolutePath(opt(args, "installation"))
    if flag(args, "secrets-file"):
      let location = opt(args, "secrets-file")
      config["secrets_file"] = %(if location.len == 0: ""
        else: absolutePath(expandTilde(location)).normalizedPath)
    if flag(args, "results-repo"):
      validateRepositoryUrl(opt(args, "results-repo"))
      config["results_repository"] = %opt(args, "results-repo")
      if config.hasKey("card_results"): config.delete("card_results")
    if flag(args, "card-results"): config["card_results"] = %opt(args, "card-results")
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
  of "set":
    setGlobal(root, args.positional[1], args.positional[2])
    if flag(args, "json"): echo pretty(loadConfig(root))
  of "config":
    let project = projectByName(root, store, args.positional[1])
    let update = args.positional.len == 4
    let report = configureProject(root, store, project, if update: args.positional[2] else: "",
      if update: args.positional[3] else: "")
    report["plans"] = listPlans(root, store, common.getStr(project, "name"))
    if report["plans"].len > 0 and report.hasKey("hint"): report.delete("hint")
    echo pretty(report)
  of "prepare":
    let project = projectByName(root, store, args.positional[1])
    let report = preparePlan(root, store, project, opt(args, "recipe"), opt(args, "budget-usd"),
                             opt(args, "key-file"), opt(args, "number"))
    echo pretty(report)
    if not flag(args, "json"):
      echo "Plan préparé. Vérifiez le fichier plan.json et le plafond avant toute autorisation."
      echo "Pour approuver et lancer cette exécution : omnitest run " & common.getStr(project, "name") &
        " --approve-plan " & common.getStr(report, "plan_sha256") & " --wait"
  of "discover", "projects", "list":
    if flag(args, "root"):
      let config = loadConfig(root)
      config["roots"] = %(@[absolutePath(expandTilde(opt(args, "root")))])
      saveConfig(root, config)
    if command != "list": discard discoverProjects(root, store)
    var warnings = initTable[string, string]()
    if command == "discover" and not flag(args, "offline"):
      for project in projectInventory(store):
        if not getBool(project["availability"], "syncable"): continue
        let name = common.getStr(project, "name")
        try:
          let lock = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
          defer: releaseLock(lock)
          let worker = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
          defer: releaseLock(worker)
          requireIdle(store, project)
          let parsed = inspectManifest(project).value
          # A historical operator may still have a v1 or missing manifest.
          if not isNativeManifest(parsed) and guardNimagentDiscoverySync(root, project, parsed): continue
          updateRefs(project, not isNativeManifest(parsed))
          project["availability"] = projectAvailability(project)
          putProject(store, project)
        except CatchableError as error: warnings[name] = error.msg
    let inventory = projectInventory(store, flag(args, "all"))
    for project in inventory:
      let name = common.getStr(project, "name")
      if name in warnings: project["sync_warning"] = %warnings[name]
      if project.hasKey("display_name") and not flag(args, "all"):
        project["registered_as"] = %name
        project["name"] = project["display_name"]
        project.delete("display_name")
    if flag(args, "json"): echo pretty(%inventory)
    else:
      for project in inventory:
        var line = common.getStr(project, "name") & "  " & common.getStr(project, "path")
        let role = common.getStr(project, "inventory_role")
        if role.len > 0 and role != common.getStr(project["availability"], "status"):
          line.add "  [" & role & "]"
        if project.hasKey("availability"):
          let availability = project["availability"]
          let status = common.getStr(availability, "status")
          if status.len > 0 and status != "ready":
            line.add "  [" & status & "] " & common.getStr(availability, "reason")
          elif not getBool(availability, "syncable"):
            line.add "  [offline only] " & common.getStr(availability, "reason")
        if project.hasKey("sync_warning"): line.add "  [sync] " & common.getStr(project, "sync_warning")
        echo line
  of "add":
    let project = addProject(root, store, at(args, 1, "Usage: omnitest add <git-url> [--name alias]"), opt(args, "name"))
    echo "Registered " & common.getStr(project, "name") & " at " & common.getStr(project, "path")
  of "register":
    let project = registerPath(root, store, absolutePath(expandTilde(at(args, 1, "Usage: omnitest register <path>"))), opt(args, "name"))
    echo "Registered " & common.getStr(project, "name")
  of "init":
    let selector = at(args, 1, "Usage: omnitest init <project-or-path>")
    var known = registeredProject(store, selector)
    let existing = dirExists(expandTilde(selector))
    let explicitTarget = selector.contains("://") or selector.startsWith("git@") or
      flag(args, "parent") or flag(args, "dest")
    if known.kind == JNull and not explicitTarget and not existing and '/' notin selector:
      discard discoverProjects(root, store, quiet = true)
      known = registeredProject(store, selector)
    if explicitTarget or
        (known.kind == JNull and (not existing or
          (not fileExists(expandTilde(selector) / ".git") and not dirExists(expandTilde(selector) / ".git")))):
      let created = initProject(root, store, selector, opt(args, "name"), opt(args, "parent"), opt(args, "dest"))
      if flag(args, "json"): echo pretty(created)
      else:
        echo common.getStr(created, "name") & "  " & common.getStr(created, "path")
        echo "Ajouter les sources et une omnicard ou testcard, puis lancer omnitest run."
      return 0
    if getBool(known, "local"):
      echo pretty(configureProject(root, store, known, "", ""))
      return 0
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
  of "ps":
    var active = newJArray()
    for run in listRuns(store):
      if common.getStr(run, "status") notin ["queued", "running", "prepared", "paused"]: continue
      let record = observeNative(root, run)
      if flag(args, "json"): active.add runSummary(record)
      else: showRun(record)
    if flag(args, "json"): echo pretty(active)
  of "run": return runCards(root, store, args)
  of "unlock":
    let selector = args.positional[1]
    let raw = args.positional[2]
    if raw.len notin 1..9 or not raw.allCharsInSet(Digits) or parseInt(raw) < 1:
      raise newException(OmniError, "Numéro de fiche attendu entre 1 et 999999999.")
    let pid = opt(args, "terminate-pid")
    if flag(args, "terminate-pid") and (pid.len notin 1..10 or
        not pid.allCharsInSet(Digits) or parseBiggestInt(pid) notin 2..int64(high(int32))):
      raise newException(OmniError, "PID Linux positif supérieur à 1 attendu.")
    let project = projectByName(root, store, selector, refresh = false)
    let recovered = unlockPrepared(root, store, project, parseInt(raw), selector, pid)
    echo pretty(recovered.report)
    if not flag(args, "json"):
      case common.getStr(recovered.report,"status")
      of "legacy_waiter":
        echo "Ancien lanceur candidat; aucune campagne soumise pour ce plan."
        echo "Vérifiez son PID, puis pour l’arrêter explicitement : omnitest unlock " &
          projectLabel(project) & " " & raw & " --terminate-pid " & $getInt(recovered.report,"pid")
      of "unlocked":
        echo "Verrous disponibles au moment du contrôle; plan conservé. Aucun lancement."
        echo "Pour poursuivre : omnitest resume " & projectLabel(project) & " " & raw & " --approve | --cancel"
      else:
        echo "Déverrouillage non confirmé. Aucun autre processus ne sera arrêté; inspectez les PID et le motif."
    return recovered.code
  of "resume":
    if flag(args, "approve") or flag(args, "cancel"):
      let raw = args.positional[^1]
      if raw.len notin 1..9 or not raw.allCharsInSet(Digits) or parseInt(raw) < 1:
        raise newException(OmniError, "Numéro de fiche attendu entre 1 et 999999999.")
      let number = parseInt(raw)
      var project: JsonNode
      if args.positional.len == 3:
        project = projectByName(root, store, args.positional[1], refresh = false)
      else:
        # A card number is not globally unique. Never guess a project.
        for candidate in listProjects(store):
          for draft in listPlans(root, store, common.getStr(candidate, "name")):
            if getInt(draft, "number") == number:
              if project != nil:
                raise newException(OmniError, "Numéro ambigu. Précisez omnitest resume PROJET NUMERO.")
              project = candidate
        if project == nil:
          raise newException(OmniError, "Aucun plan préparé avec ce numéro.")
      var approved: JsonNode
      try:
        if flag(args, "cancel"):
          let cancelled = cancelPrepared(root, store, project, number)
          if flag(args, "json"): echo pretty(cancelled)
          else: echo "Fiche " & $number & " annulée avant autorisation. Plan et preuves conservés."
          return 0
        approved = approvePrepared(root, store, project, number, not flag(args, "no-publish"))
      except LockBusyError:
        raise newException(OmniError, "Projet réellement verrouillé. Diagnostiquer avec omnitest unlock " &
          projectLabel(project) & " " & $number & ". Si une ancienne commande attend " &
          "encore l’autorisation, interrompez-la dans son terminal (Ctrl+C) ou identifiez son PID " &
          "avec unlock. Sinon consultez omnitest ps. Ne supprimez pas les fichiers .lock.")
      # Submission is already durable: never suggest a second approval if
      # starting the controller races another legitimate project operation.
      let id = common.getStr(approved, "id")
      try: dispatchRun(root, store, approved)
      except LockBusyError:
        stderr.writeLine("Plan autorisé et soumis; démarrage différé. Reprise : omnitest resume " & id)
        if not flag(args, "wait"):
          showRun(getRun(store, id), flag(args, "json"))
          return 0
      if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
      showRun(getRun(store, id), flag(args, "json"))
      return 0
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
    dispatchRun(root, store, run, explicitResume = true)
    if flag(args, "wait"): return waitCampaign(root, store, id, flag(args, "json"))
    showRun(run, flag(args, "json"))
  of "logs", "view":
    let selector = at(args, 1, "Campaign or project required")
    logs(root, store, selector, flag(args, "follow"), command == "view" and selector == "all")
  of "stop":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    if run.hasKey("native"):
      return stopNativeCampaign(root, common.getStr(run, "id"))
    writeJson(root / "runs" / common.getStr(run, "id") / "stop.request", %*{"requested_at": nowIso()})
    echo "Stop requested for " & common.getStr(run, "id")
  of "abandon":
    let run = abandonCampaign(root, store, at(args, 1, "Exact campaign ID required"))
    showRun(run, flag(args, "json"))
  of "attach":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    if not run.hasKey("native"):
      raise newException(OmniError, "This campaign uses detached processes; inspect omnitest logs")
    return attachNativeCampaign(root, common.getStr(run, "id"))
  of "report":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    echo writeReports(root, run)
  of "performance":
    let run = selectRun(root, store, at(args, 1, "Campaign or project required"))
    echo pretty(performanceSummary(run))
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
