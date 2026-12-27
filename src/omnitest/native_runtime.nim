## Durable native campaigns. Native receipts/ledger decide recovery, never exit codes.
import std/[os, json, times, monotimes]
import posix
import ./[common, storage, campaign_protocol, native_publication]
import ./backends/tmux

proc field(node: JsonNode, key: string, fallback = ""): string = common.getStr(node, key, fallback)
proc clone(node: JsonNode): JsonNode = parseJson($node)
proc node(node: JsonNode, key: string): JsonNode =
  if node != nil and node.kind == JObject and node.hasKey(key): node[key] else: newJObject()
proc directory(root, id: string): string = safePath(root / "runs", id)
proc projectLock(root, project: string): string = root / "locks" / ("project-" & digest(project) & ".lock")

proc readOptional(path: string): JsonNode =
  var information: Stat
  if lstat(path.cstring, information) != 0:
    if errno == ENOENT: return newJNull()
    raise newException(OmniError, "Native recovery evidence cannot be inspected; it was preserved")
  readProtocolJson(path)

proc save(store: Store, run: JsonNode, event = "") =
  putRun(store, run)
  if event.len > 0: appendEvent(store, field(run, "id"), event, newJObject())

proc lockBusy(path: string): bool =
  try:
    let descriptor = acquireLock(path)
    releaseLock(descriptor)
  except LockBusyError:
    return true

proc waitLock(path: string): cint =
  let deadline = getMonoTime() + initDuration(seconds = 12)
  while true:
    try: return acquireLock(path)
    except LockBusyError:
      if getMonoTime() >= deadline: raise
      sleep(40)

proc ensureNative(run: JsonNode) =
  if run.kind != JObject or not run.hasKey("native") or run["native"].kind != JObject:
    raise newException(OmniError, "Campaign has no native execution record")

proc capability(run: JsonNode, name: string): bool =
  getBool(node(run["native"], "capabilities"), name)

proc requireCapability(run: JsonNode, name: string) =
  if not capability(run, name):
    raise newException(OmniError, "Native adapter does not support required operation: " & name)

proc createNativeRun*(root: string, store: Store, project, manifest, campaign: JsonNode,
                      sha: string, bindings: JsonNode): JsonNode =
  let projectName = field(project, "name")
  let requestId = field(campaign, "request_id")
  if requestId.len == 0: raise newException(OmniError, "Native campaign needs a stable request_id")
  result = getNativeRun(store, projectName, requestId)
  if result.kind != JNull: return
  let id = newId("run")
  let path = directory(root, id)
  let adapterExecution = %*{"repository": field(project, "path"), "argv": campaign["adapter_argv"]}
  adapterExecution["identity"] = nativeExecutionIdentity(adapterExecution)
  let execution = %*{"repository": field(project, "path"), "argv": [], "output": path / "native"}
  let ownership = %*{
    "lock_path": root / "locks" / ("worker-" & digest(projectName) & ".lock"),
    "gate_path": root / "locks" / ("native-gate-" & digest(projectName) & ".lock"),
    "permit_path": path / "native-permit.json", "receipt_path": path / "native-owner.json"}
  let candidate = %*{"record_schema_version": 2, "id": id, "project": projectName,
    "path": field(project, "path"), "source_sha": sha, "source_repository": field(project, "remote"),
    "manifest": clone(manifest), "manifest_digest": digest($manifest), "project_record": clone(project),
    "status": "planned", "created_at": nowIso(), "updated_at": nowIso(),
    "host": {"os": hostOS, "architecture": hostCPU}, "omnitest_version": OmnitestVersion,
    "units": [], "complete": true, "execution_complete": false,
    "publication": {"status": "pending"}, "native": {
      "protocol": NativeProtocol, "adapter": field(campaign, "adapter"), "campaign": clone(campaign),
      "bindings": clone(bindings), "execution": execution, "adapter_execution": adapterExecution,
      "ownership": ownership, "generation": 0, "native_campaign_id": "", "plan_sha256": "",
      "submitted": false, "user_paused": false, "resume_requested": false, "start_intent": false,
      "auto_publish": getBool(loadConfig(root), "auto_publish", true),
      "outcome_policy": "qualified_execution"}}
  result = reserveNativeRun(store, candidate)
  if field(result, "id") == id:
    createDir(path)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
    writeJson(field(ownership, "permit_path"), %*{"run_id": id, "generation": 0, "allowed": false})

proc importResponse(store: Store, run, response: JsonNode, operation: string, persistResult = true) =
  let native = run["native"]
  let data = response["data"]
  if operation == "reconcile" and not data.hasKey("recovery"):
    raise newException(OmniError, "Native reconciliation did not provide a recovery decision")
  for key in ["native_campaign_id", "plan_sha256", "source_sha"]:
    if field(response, key).len > 0: native[key] = response[key]
  if data.hasKey("execution"):
    if data["execution"].kind != JObject:
      raise newException(OmniError, "Native adapter returned an invalid execution reference")
    if operation != "plan" and field(native, "native_campaign_id").len > 0 and
        data["execution"] != native["execution"]:
      raise newException(OmniError, "Native execution reference changed after planning")
    native["execution"] = clone(data["execution"])
  if data.hasKey("status"):
    let status = data["status"]
    if status.kind != JObject or not status.hasKey("execution") or status["execution"].kind != JObject:
      raise newException(OmniError, "Native adapter returned an invalid structured status")
    let execution = status["execution"]
    let state = field(execution, "state")
    if state notin ["planned", "prepared", "running", "paused", "interrupted", "completed", "blocked"] or
        not execution.hasKey("complete") or execution["complete"].kind != JBool:
      raise newException(OmniError, "Native adapter returned an unsupported execution state")
    if state == "completed" and not getBool(execution, "complete"):
      raise newException(OmniError, "Native adapter completion receipt is inconsistent")
    native["status"] = clone(status)
    run["execution_complete"] = %getBool(execution, "complete")
    if getBool(execution, "complete"):
      let harness = node(status, "harness")
      run["status"] = %(if getBool(harness, "qualified") and not getBool(harness, "invalid_harness"):
        "passed" else: "failed")
      if not run.hasKey("finished_at"): run["finished_at"] = %nowIso()
    else:
      run["status"] = %state
    # A status/reconcile read during an explicit resume still describes the
    # preceding pause. It must not restore the operator flag we just cleared.
    # A new pause returned by stop or resume remains authoritative.
    if state == "paused" and not (operation in ["status", "reconcile"] and
        getBool(native, "resume_requested")):
      native["user_paused"] = %true
  if data.hasKey("recovery"):
    let recovery = data["recovery"]
    if recovery.kind != JObject or field(recovery, "action") notin ["observe", "resume", "blocked", "finalize"] or
        not recovery.hasKey("allowed") or recovery["allowed"].kind != JBool:
      raise newException(OmniError, "Native adapter returned an invalid recovery decision")
    native["recovery"] = clone(recovery)
  native["last_operation"] = %operation
  if persistResult: save(store, run, "native_" & operation & "_observed")

proc invoke(root: string, store: Store, run: JsonNode, operation: string,
            timeoutSeconds = 120): JsonNode =
  result = callNativeAdapter(root, run, operation, timeoutSeconds)
  importResponse(store, run, result, operation)

proc describe(root: string, store: Store, run: JsonNode) =
  let response = callNativeAdapter(root, run, "describe")
  let data = response["data"]
  if not data.hasKey("capabilities") or data["capabilities"].kind != JObject:
    raise newException(OmniError, "Native adapter must declare its capabilities")
  run["native"]["capabilities"] = clone(data["capabilities"])
  run["native"]["financial_authority"] = %field(data["capabilities"], "financial_authority", field(data, "financial_authority"))
  run["native"]["credential_mode"] = %field(data["capabilities"], "credential_mode", field(data, "credential_mode"))
  let bindings = run["native"]["bindings"]
  if (bindings.hasKey("financial_parent") or bindings.hasKey("budget_allowance")) and
      field(run["native"], "financial_authority").len == 0:
    raise newException(OmniError, "Native adapter must identify the authority that admits financial requests")
  for operation in ["plan", "prepare", "start", "status", "reconcile", "idempotent_start"]:
    requireCapability(run, operation)
  if not getBool(nativeRequest(run, "status"), "publication_enabled", true):
    requireCapability(run, "no_publish")
  save(store, run, "native_capabilities_verified")

proc preparePlan(root: string, store: Store, run: JsonNode, prepare: bool) =
  describe(root, store, run)
  if field(run["native"], "native_campaign_id").len == 0:
    discard invoke(root, store, run, "plan")
  else:
    discard invoke(root, store, run, "status")
  if prepare and field(node(node(run["native"], "status"), "execution"), "state") == "planned":
    discard invoke(root, store, run, "prepare", 1800)

proc recordFailure(store: Store, run: JsonNode, error: ref CatchableError) =
  var code = "native_precondition"
  if error of NativeProtocolError: code = (ref NativeProtocolError)(error).code
  run["status"] = %"blocked"
  run["reason"] = %("Native campaign blocked (" & code & "); inspect doctor and preserved native receipts")
  run["native"]["failure_code"] = %code
  run["native"]["recovery"] = %*{"action": "blocked", "allowed": false, "reason_code": code}
  run["complete"] = %true
  save(store, run, "native_blocked")

proc planNativeCampaign*(root, runId: string, prepare = false): JsonNode =
  let store = openStore(root)
  defer: store.close()
  result = getRun(store, runId)
  ensureNative(result)
  if not prepare and field(result["native"], "native_campaign_id").len > 0:
    # Existing plan observation must not contend with its live controller or
    # mutate historical evidence, even when execution has already completed.
    let response = callNativeAdapter(root, result, "status")
    importResponse(store, result, response, "status", persistResult = false)
    return
  let fd = acquireLock(projectLock(root, field(result, "project")))
  defer: releaseLock(fd)
  result = getRun(store, runId)
  try:
    preparePlan(root, store, result, prepare)
    result["complete"] = %true
    save(store, result)
  except CatchableError as error:
    recordFailure(store, result, error)
    raise

proc launchPath(root, runId: string): string = directory(root, runId) / "tmux-launch.json"
proc readyPath(root, runId: string, generation: int): string = directory(root, runId) / ("tmux-ready-" & $generation & ".json")

proc handoff(root: string, store: Store, run, observed: JsonNode): int =
  let id = field(run, "id")
  let generation = getInt(run["native"], "generation")
  let until = getMonoTime() + initDuration(seconds = 8)
  var ready = newJNull()
  while getMonoTime() < until:
    ready = readOptional(readyPath(root, id, generation))
    if ready.kind != JNull: break
    if not identityAlive(field(observed, "pane_identity")): break
    sleep(25)
  if ready.kind != JObject or field(ready, "run_id") != id or getInt(ready, "generation") != generation or
      field(ready, "identity") != field(observed, "pane_identity") or
      field(ready, "pane_id") != field(observed, "pane_id") or not identityAlive(field(ready, "identity")):
    raise newException(OmniError, "tmux session ownership was not acknowledged; no native launch was permitted")
  run["native"]["tmux"] = clone(observed)
  if field(run["native"], "origin").len == 0: run["native"]["origin"] = %"tmux"
  run["controller_pid"] = %getInt(observed, "pane_pid")
  run["controller_identity"] = ready["identity"]
  save(store, run, "native_tmux_owned")
  writeJson(launchPath(root, id), %*{"run_id": id, "generation": generation, "allowed": true})
  getInt(observed, "pane_pid")

proc hasNativeProcesses(native: JsonNode): bool =
  let execution = node(node(native, "status"), "execution")
  execution.hasKey("live_processes") and execution["live_processes"].kind == JArray and
    execution["live_processes"].len > 0

proc finishObserved(root: string, store: Store, run: JsonNode) =
  try: finishNativePublication(root, store, run)
  except CatchableError:
    run["publication"] = %*{"status": "pending", "reason": "Native execution is complete; publication needs reconciliation"}
  run["complete"] = %true
  save(store, run, "native_historical_completion_observed")

proc observeBeforeTmux(root: string, store: Store, run: JsonNode, explicitResume: bool): bool =
  ## Planning can discover an already running historical native campaign. It
  ## stays in its original terminal until the adapter authorizes a new start.
  let native = run["native"]
  if native.hasKey("tmux"): return false
  let lock = acquireLock(projectLock(root, field(run, "project")))
  defer: releaseLock(lock)
  native["submitted"] = %true
  if explicitResume:
    native["resume_requested"] = %true
    native["user_paused"] = %false
    let stop = directory(root, field(run, "id")) / "stop.request"
    if fileExists(stop): removeFile(stop)
  run["complete"] = %false
  save(store, run, "native_prelaunch_observation")
  try:
    if field(native, "origin") == "external" and field(native, "native_campaign_id").len > 0:
      discard invoke(root, store, run, "status")
    else:
      preparePlan(root, store, run, false)
    if getBool(run, "execution_complete"):
      if field(native, "origin").len == 0: native["origin"] = %"historical"
      finishObserved(root, store, run)
      return true
    let phase = field(node(node(native, "status"), "execution"), "state")
    if hasNativeProcesses(native):
      # The adapter may know that a legacy worker is alive without proving its
      # PID identity. That is sufficient to forbid a second runner, never to
      # signal the reported PID or claim ownership of its terminal.
      native["origin"] = %"external"
      native["start_intent"] = %true
      run["status"] = %"running"
      save(store, run, "native_external_process_observed")
      return true
    if field(native, "origin") == "external" or phase in ["running", "paused", "interrupted", "blocked"]:
      native["origin"] = %"external"
      native["start_intent"] = %true
      discard invoke(root, store, run, "reconcile")
      if getBool(run, "execution_complete"):
        finishObserved(root, store, run)
        return true
      let recovery = node(native, "recovery")
      if hasNativeProcesses(native) or field(recovery, "action") == "observe":
        run["status"] = %"running"
        save(store, run, "native_external_process_observed")
        return true
      if field(recovery, "action") != "resume" or not getBool(recovery, "allowed"):
        let currentPhase = field(node(node(native, "status"), "execution"), "state")
        run["status"] = %(if currentPhase == "paused": "paused" else: "blocked")
        run["reason"] = %"Native receipts do not authorize further execution; inspect status and the native recovery decision"
        run["complete"] = %true
        save(store, run, "native_external_recovery_blocked")
        try: finishNativePublication(root, store, run)
        except CatchableError: discard
        return true
    false
  except CatchableError as error:
    if getBool(run, "execution_complete"):
      finishObserved(root, store, run)
    else:
      recordFailure(store, run, error)
    true

proc startNativeDetached*(root, runId: string, explicitResume = false): int =
  let store = openStore(root)
  defer: store.close()
  let launchFd = waitLock(root / "locks" / ("native-launch-" & digest(runId) & ".lock"))
  defer: releaseLock(launchFd)
  let run = getRun(store, runId)
  ensureNative(run)
  let native = run["native"]
  if getBool(run, "execution_complete"):
    finishNativePublication(root, store, run)
    run["complete"] = %true
    save(store, run)
    return 0
  if not explicitResume and fileExists(directory(root, runId) / "stop.request") and
      not identityAlive(field(run, "controller_identity")):
    var stoppedControl: cint
    try:
      stoppedControl = acquireLock(root / "locks" / ("native-control-" & digest(runId) & ".lock"))
    except LockBusyError:
      return 0
    defer: releaseLock(stoppedControl)
    let current = getRun(store, runId)
    if getBool(current, "execution_complete"):
      finishObserved(root, store, current)
    elif field(current, "status") == "paused" and getBool(current, "complete") and
        getBool(current["native"], "user_paused"):
      return 0
    else:
      # The marker proves an operator request, not that every native child has
      # stopped. Preserve the request without creating a replacement terminal.
      current["native"]["user_paused"] = %true
      current["native"]["resume_requested"] = %false
      current["status"] = %"interrupted"
      current["complete"] = %false
      current["reason"] = %"Stop was requested but native termination is not confirmed; run omnitest stop again to verify it"
      save(store, current, "native_stop_confirmation_pending")
    return 0
  if getBool(native, "user_paused") and not explicitResume: return 0
  if field(run, "status") == "blocked" and not explicitResume and
      field(node(native, "recovery"), "action") == "blocked" and
      not getBool(node(native, "recovery"), "allowed"):
    return 0
  let launch = readOptional(launchPath(root, runId))
  if identityAlive(field(run, "controller_identity")) and getBool(launch, "allowed"):
    return getInt(run, "controller_pid")
  if observeBeforeTmux(root, store, run, explicitResume): return 0
  discard tmuxVersion()
  let observed = inspectTmux(root, runId)
  if observed.kind == JObject:
    if not getBool(observed, "pane_dead"):
      return handoff(root, store, run, observed)
    if not sameTmux(node(native, "tmux"), observed):
      let ready = readOptional(readyPath(root, runId, getInt(native, "generation")))
      if ready.kind != JObject or field(ready, "run_id") != runId or
          getInt(ready, "generation") != getInt(native, "generation") or
          not sameTmux(node(ready, "tmux"), observed):
        raise newException(OmniError, "A foreign tmux session has the campaign name; it was left unchanged")
      native["tmux"] = clone(ready["tmux"])
    removeOwnedTmux(root, runId, native["tmux"])
  if explicitResume:
    native["resume_requested"] = %true
    native["user_paused"] = %false
    let stop = directory(root, runId) / "stop.request"
    if fileExists(stop): removeFile(stop)
  native["submitted"] = %true
  native["generation"] = %(getInt(native, "generation") + 1)
  let generation = getInt(native, "generation")
  let ownership = native["ownership"]
  let gate = acquireLock(field(ownership, "gate_path"))
  try:
    if not lockBusy(field(ownership, "lock_path")):
      writeJson(field(ownership, "permit_path"), %*{"run_id": runId, "generation": generation, "allowed": false})
    run["status"] = %"queued"
    run["complete"] = %false
    save(store, run, "native_launch_reserved")
    writeJson(launchPath(root, runId), %*{"run_id": runId, "generation": generation, "allowed": false})
  finally: releaseLock(gate)
  let created = createTmux(root, runId, generation, liveExecutablePath(), field(run, "path"))
  handoff(root, store, run, created)

proc grantPaidPermit(root: string, store: Store, run: JsonNode, operation: string): bool =
  let native = run["native"]
  let ownership = native["ownership"]
  let gate = acquireLock(field(ownership, "gate_path"))
  defer: releaseLock(gate)
  if lockBusy(field(ownership, "lock_path")): return false
  if fileExists(directory(root, field(run, "id")) / "stop.request"):
    native["user_paused"] = %true
    run["status"] = %"paused"
    return false
  native["start_intent"] = %true
  native["operation_intent"] = %*{"operation": operation,
    "generation": getInt(native, "generation"), "created_at": nowIso()}
  # The controller is executing an admitted operation. Keep the last native
  # receipt separately; an old paused/prepared receipt cannot hide a crash of
  # this running controller from recovery while the bridge call is blocking.
  run["status"] = %"running"
  save(store, run, "native_" & operation & "_intent")
  writeJson(field(ownership, "permit_path"), %*{"allowed": true, "run_id": field(run, "id"),
    "generation": getInt(native, "generation"), "native_campaign_id": field(native, "native_campaign_id"),
    "source_sha": field(native, "source_sha", field(run, "source_sha")), "plan_sha256": field(native, "plan_sha256")})
  true

proc runNativeCampaign*(root, runId: string, generation: int): int =
  let store = openStore(root)
  defer: store.close()
  var run = getRun(store, runId)
  ensureNative(run)
  if getInt(run["native"], "generation") != generation: return 75
  if getEnv("TMUX_PANE").len == 0:
    raise newException(OmniError, "Native controller must run inside its verified tmux pane")
  let pane = inspectTmux(root, runId)
  if pane.kind != JObject or getInt(pane, "pane_pid") != int(getpid()) or
      field(pane, "pane_id") != getEnv("TMUX_PANE"):
    raise newException(OmniError, "Native controller cannot prove its tmux pane identity")
  writeJson(readyPath(root, runId, generation), %*{"run_id": runId, "generation": generation,
    "pid": int(getpid()), "identity": processIdentity(int(getpid())), "pane_id": getEnv("TMUX_PANE"),
    "tmux": pane})
  let deadline = getMonoTime() + initDuration(seconds = 15)
  var permitted = false
  while getMonoTime() < deadline:
    let receipt = readOptional(launchPath(root, runId))
    if receipt.kind == JObject and getInt(receipt, "generation") == generation and getBool(receipt, "allowed"):
      permitted = true
      break
    sleep(25)
  if not permitted: return 75
  let lock = acquireLock(projectLock(root, field(run, "project")))
  defer: releaseLock(lock)
  let controllerLock = acquireLock(root / "locks" / ("native-control-" & digest(runId) & ".lock"))
  defer: releaseLock(controllerLock)
  run = getRun(store, runId)
  if getInt(run["native"], "generation") != generation: return 75
  let native = run["native"]
  run["controller_pid"] = %int(getpid())
  run["controller_identity"] = %processIdentity(int(getpid()))
  run["complete"] = %false
  save(store, run, "native_controller_started")
  try:
    if getBool(run, "execution_complete"):
      finishNativePublication(root, store, run)
    else:
      echo "Native campaign ", field(native["campaign"], "id"), ": preparing or reconciling"
      preparePlan(root, store, run, not getBool(native, "start_intent"))
      while not getBool(run, "execution_complete"):
        if fileExists(directory(root, runId) / "stop.request"):
          native["user_paused"] = %true
          if not getBool(native, "start_intent"):
            run["status"] = %"paused"
            break
          requireCapability(run, "stop")
          discard invoke(root, store, run, "stop", 30)
          break
        discard invoke(root, store, run, "reconcile")
        if getBool(run, "execution_complete"): break
        let recovery = node(native, "recovery")
        let phase = field(node(node(native, "status"), "execution"), "state")
        let owned = lockBusy(field(native["ownership"], "lock_path"))
        if owned or field(recovery, "action") == "observe":
          run["status"] = %"running"
          save(store, run)
          sleep(1000)
          discard invoke(root, store, run, "status")
          continue
        if phase == "paused" and not getBool(native, "resume_requested"):
          native["user_paused"] = %true
          run["status"] = %"paused"
          break
        var operation = ""
        if not getBool(native, "start_intent") and phase == "prepared" and getBool(recovery, "allowed"):
          operation = "start"
        elif field(recovery, "action") == "resume" and getBool(recovery, "allowed"):
          if field(native["campaign"], "recovery") != "native":
            raise newException(OmniError, "Native campaign does not permit automatic business recovery")
          requireCapability(run, "resume")
          operation = "resume"
        else:
          run["status"] = %(if phase == "paused": "paused" else: "blocked")
          run["reason"] = %"Native receipts do not authorize further execution; inspect status and the native recovery decision"
          break
        if not grantPaidPermit(root, store, run, operation):
          if getBool(native, "user_paused"): break
          sleep(100)
          continue
        echo "Native campaign: ", operation, " ", field(native, "native_campaign_id")
        discard invoke(root, store, run, operation, 0)
        native["resume_requested"] = %false
        if field(node(node(native, "status"), "execution"), "state") in ["blocked", "paused", "interrupted"]:
          break
      if fileExists(directory(root, runId) / "stop.request") and not getBool(run, "execution_complete"):
        native["user_paused"] = %true
        if not lockBusy(field(native["ownership"], "lock_path")): run["status"] = %"paused"
      finishNativePublication(root, store, run)
    run["complete"] = %true
    save(store, run, "native_controller_finished")
  except CatchableError as error:
    if fileExists(directory(root, runId) / "stop.request"): native["user_paused"] = %true
    if getBool(run, "execution_complete"):
      # A report/transport failure cannot rewrite an acknowledged business
      # outcome or make a sealed execution eligible for another paid attempt.
      run["publication"] = %*{"status": "pending", "reason": "Native execution is complete; publication needs reconciliation"}
      run["complete"] = %true
      save(store, run, "native_publication_deferred")
    else:
      recordFailure(store, run, error)
      try: finishNativePublication(root, store, run)
      except CatchableError: discard
  echo "Native campaign: ", field(run, "status")
  if field(run, "status") == "passed": 0 elif field(run, "status") == "failed": 1 else: 2

proc stopNativeCampaign*(root, runId: string): int =
  let store = openStore(root)
  defer: store.close()
  let launchLock = waitLock(root / "locks" / ("native-launch-" & digest(runId) & ".lock"))
  defer: releaseLock(launchLock)
  var run = getRun(store, runId)
  ensureNative(run)
  if getBool(run, "execution_complete"): return 0
  writeJson(directory(root, runId) / "stop.request", %*{"requested_at": nowIso()})
  var response = newJNull()
  if field(run["native"], "native_campaign_id").len > 0 and getBool(run["native"], "start_intent"):
    requireCapability(run, "stop")
    response = callNativeAdapter(root, run, "stop", 30)
  var controllerLock: cint
  try:
    controllerLock = acquireLock(root / "locks" / ("native-control-" & digest(runId) & ".lock"))
  except LockBusyError:
    # The live controller is the single writer of its document. In particular,
    # a stale stop snapshot must not overwrite its final complete=true write.
    # It will consume the durable marker after its native operation returns.
    appendEvent(store, runId, "native_pause_requested", newJObject())
    return 0
  defer: releaseLock(controllerLock)
  run = getRun(store, runId)
  if getBool(run, "execution_complete"):
    finishObserved(root, store, run)
    return 0
  if response.kind == JObject:
    importResponse(store, run, response, "stop")
    if getBool(run, "execution_complete"):
      finishObserved(root, store, run)
      return 0
  run["native"]["user_paused"] = %true
  run["native"]["resume_requested"] = %false
  let phase = field(node(node(run["native"], "status"), "execution"), "state")
  if not lockBusy(field(run["native"]["ownership"], "lock_path")) and
      not hasNativeProcesses(run["native"]) and
      (not getBool(run["native"], "start_intent") or phase in ["paused", "interrupted", "blocked"]):
    run["status"] = %"paused"
    run["complete"] = %true
  else:
    run["status"] = %"interrupted"
    run["complete"] = %false
    run["reason"] = %"Stop was requested but native termination is not confirmed; run omnitest stop again to verify it"
  save(store, run, "native_pause_requested")
  0

proc attachNativeCampaign*(root, runId: string): int =
  let store = openStore(root)
  defer: store.close()
  let run = getRun(store, runId)
  ensureNative(run)
  if not run["native"].hasKey("tmux"):
    raise newException(OmniError, "This native campaign has no owned tmux session; historical processes are observed in place")
  attachTmux(root, runId, run["native"]["tmux"])
