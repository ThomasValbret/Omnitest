## Durable, single-checkout campaign execution for Linux.
## The controller owns SQLite. Independent workers own atomic attempt files.
import std/[json, os, strutils, strtabs, times, monotimes, posix]
import ./backends/tmux
import ./capacity
import ./yek
import ./[common, storage, manifest, environment, projects, publisher, cache, campaign_protocol, proof_depth]

proc immediateExit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}
# Nim's POSIX binding does not expose this Linux fcntl flag.
var OpenNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

proc field(node: JsonNode, key: string, default = ""): string =
  common.getStr(node, key, default)

proc number(node: JsonNode, key: string, default = 0): int =
  common.getInt(node, key, default)

proc flag(node: JsonNode, key: string, default = false): bool =
  common.getBool(node, key, default)

proc clone(node: JsonNode): JsonNode = parseJson($node)

proc safeError(root: string, project, manifest: JsonNode, message: string): string =
  try:
    result = redact(message, secretValues(root, project, manifest))
  except CatchableError:
    result = "Operation failed; the environment profile is unavailable"

proc isUnitTerminal(status: string): bool =
  status notin ["pending", "running", "dispatching", ""]

proc runDirectory(root, runId: string): string =
  safePath(root / "runs", runId)

proc campaignLockKey*(project: JsonNode): string =
  ## Only a reviewed plan on its own validated detached checkout may use a
  ## checkout-specific lock. Its registration/profile/publication stay intact.
  let approval = project{"card_inputs","approval"}
  if flag(approval, "independent") and field(approval, "isolated_checkout").len > 0 and
      field(approval, "isolated_checkout") == field(project, "path"):
    return "isolated-plan:" & field(project, "path")
  field(project, "name")

proc projectLock(root, name: string): string =
  root / "locks" / ("project-" & digest(name) & ".lock")

proc workerLock(root, name: string): string =
  root / "locks" / ("worker-" & digest(name) & ".lock")

proc tryLock(path: string): cint =
  try:
    result = acquireLock(path)
  except LockBusyError:
    result = -1

proc bootId(): string =
  readFile("/proc/sys/kernel/random/boot_id").strip()

proc safeRead(path: string): JsonNode =
  if fileExists(path):
    try:
      return readJson(path)
    except CatchableError:
      discard
  newJNull()

proc persist(store: Store, run: JsonNode, kind = "", detail: JsonNode = nil) =
  run["updated_at"] = %nowIso()
  putRun(store, run)
  if kind.len > 0:
    appendEvent(store, field(run, "id"), kind,
      if detail.isNil: newJObject() else: detail)

proc closeDescriptorsExcept(keep: seq[cint]) =
  ## Called in the post-fork child only. Do not retain SQLite/lock handles.
  var descriptors: seq[cint]
  for _, path in walkDir("/proc/self/fd"):
    try:
      let fd = parseInt(extractFilename(path)).cint
      if fd > 2 and fd notin keep:
        descriptors.add(fd)
    except ValueError:
      discard
  for fd in descriptors:
    discard posix.close(fd)

proc redirectToFile(path: string) =
  let input = posix.open("/dev/null", O_RDONLY)
  let output = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND, 0o600)
  if input < 0 or output < 0:
    immediateExit(125)
  discard dup2(input, 0)
  discard dup2(output, 1)
  discard dup2(output, 2)
  if input > 2: discard posix.close(input)
  if output > 2: discard posix.close(output)

proc spawnDetached(root: string, arguments: seq[string], logPath: string): int =
  # The forked child still runs this image, even if its parent exits before
  # exec or the installed binary has been replaced in the meantime.
  let argv = @["omnitest"] & arguments
  let child = posix.fork()
  if child < 0:
    raise newException(OmniError, "Cannot start detached process")
  if child == 0:
    if posix.setsid() < 0:
      immediateExit(125)
    discard posix.umask(0o077)
    putEnv("OMNITEST_HOME", root)
    redirectToFile(logPath)
    closeDescriptorsExcept(@[])
    let cargs = allocCStringArray(argv)
    discard posix.execv("/proc/self/exe", cargs)
    immediateExit(127)
  int(child)

proc startDetached*(root: string, runId: string): int =
  let directory = runDirectory(root, runId)
  createDir(directory)
  spawnDetached(root, @["__run", runId], directory / "controller.log")

proc reapChildren*() =
  ## For the long-lived service/controller only, never a worker waiting for its
  ## test. Exit status is already kept in the worker's durable result.
  var status: cint
  while true:
    let child = posix.waitpid(Pid(-1), status, WNOHANG)
    if child > 0: continue
    if child < 0 and errno == EINTR: continue
    break

proc resolveExecutable(command, cwd: string, env: StringTableRef): string =
  if command.contains('/'):
    result = if command.isAbsolute: command else: absolutePath(command, cwd)
    if posix.access(result.cstring, X_OK) != 0:
      raise newException(OmniError, "Test executable is unavailable")
    return
  let search = env.getOrDefault("PATH", "/usr/local/bin:/usr/bin:/bin")
  for item in search.split(':'):
    let directory = if item.len == 0: cwd
                    elif item.isAbsolute: item
                    else: absolutePath(item, cwd)
    let candidate = directory / command
    if fileExists(candidate) and posix.access(candidate.cstring, X_OK) == 0:
      return candidate
  raise newException(OmniError, "Test executable is unavailable: " & command)

proc killGroup(group: int, signal: cint) =
  if group > 1:
    discard posix.kill(Pid(-group), signal)

proc groupActive(group: int): bool =
  ## kill(-pgid, 0) also reports zombies, which may remain until init reaps them.
  ## Only a live group member can still mutate the checkout or retain resources.
  for _, path in walkDir("/proc"):
    let name = extractFilename(path)
    if name.len == 0 or name[0] notin {'0'..'9'}: continue
    try:
      let stat = readFile(path / "stat")
      let tail = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace()
      if tail.len > 3 and tail[0] notin ["Z", "X"] and parseInt(tail[2]) == group:
        return true
    except CatchableError:
      discard

proc groupHasMarker(group: int, attemptId: string): bool =
  if attemptId.len == 0: return false
  let marker = "OMNITEST_ATTEMPT_ID=" & attemptId
  for _, path in walkDir("/proc"):
    let name = extractFilename(path)
    if name.len == 0 or name[0] notin {'0'..'9'}: continue
    try:
      let stat = readFile(path / "stat")
      let tail = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace()
      if tail.len > 3 and tail[0] notin ["Z", "X"] and parseInt(tail[2]) == group:
        if marker in readFile(path / "environ").split('\0'): return true
    except CatchableError:
      discard

proc finishGroup(group: int): bool {.discardable.} =
  ## A test which exits must not leave ordinary background children running.
  if group <= 1: return true
  killGroup(group, SIGTERM)
  let deadline = getMonoTime() + initDuration(milliseconds = 250)
  while getMonoTime() < deadline:
    if not groupActive(group): return true
    sleep(20)
  killGroup(group, SIGKILL)
  let killDeadline = getMonoTime() + initDuration(seconds = 2)
  while getMonoTime() < killDeadline:
    if not groupActive(group): return true
    sleep(20)
  not groupActive(group)

proc workerResult(spec: JsonNode, status: string, started: string,
                  elapsed: int, code = -1, signal = 0,
                  reason = ""): JsonNode =
  %*{"id": field(spec, "attempt_id"), "status": status,
     "started_at": started, "finished_at": nowIso(),
     "duration_ms": elapsed, "exit_code": code, "signal": signal,
     "reason": reason, "log_path": field(spec, "log_path")}

proc drainOutput(fd: cint, output: File, buffer, diagnosticTail: var string, secrets: seq[string],
                 final = false): bool =
  var data: array[16384, char]
  while true:
    let count = posix.read(fd, addr data[0], data.len)
    if count < 0 and errno == EINTR: continue
    if count <= 0: break
    let size = buffer.len
    buffer.setLen(size + count)
    copyMem(addr buffer[size], addr data[0], count)
    result = true
    if not final and buffer.len >= 262144: break
  if result or final:
    let safe = safeLogPrefix(buffer, secrets, final)
    output.write(safe.text)
    output.flushFile()
    # Keep only a bounded tail of the already masked stream. Never publish
    # raw output (including output from a recipe holding its own credentials).
    diagnosticTail.add(safe.text)
    if diagnosticTail.len > 4096:
      diagnosticTail = diagnosticTail[^4096..^1]
    buffer = buffer[safe.consumed..^1]

proc workerMain*(root: string, specPath: string): int =
  ## This process intentionally never opens SQLite. A killed controller cannot
  ## stop its test, consume its pipes or lose its final result.
  let spec = readJson(specPath)
  let directory = parentDir(specPath)
  let resultPath = directory / "result.json"
  let permitPath = directory / "permit.json"
  let pidPath = directory / "pid.json"
  let attemptFd = tryLock(directory / "attempt.lock")
  if attemptFd < 0: return 75
  defer: releaseLock(attemptFd)
  if fileExists(resultPath): return 0
  let permit = safeRead(permitPath)
  if not flag(permit, "allowed"):
    return 75

  let started = nowIso()
  let began = getMonoTime()
  var metadata = %*{"worker_pid": int(getpid()),
    "worker_identity": processIdentity(int(getpid())),
    "boot_id": bootId(), "task_pid": 0, "task_identity": "",
    "group": 0, "attempt_id": field(spec, "attempt_id"), "started_at": started}
  writeJson(pidPath, metadata)
  let project = spec["project"]
  var executionFd: cint = -1
  var grant: CapacityGrant
  var task: Pid = 0
  var taskFinished = false
  var releaseExecutionLock = true
  var secrets: seq[string]
  try:
    # A previous worker may have committed its result a few milliseconds before
    # releasing its lock. Wait briefly rather than reporting a false conflict.
    let lockDeadline = getMonoTime() + initDuration(seconds = 5)
    while executionFd < 0 and getMonoTime() < lockDeadline:
      executionFd = tryLock(workerLock(root, campaignLockKey(project)))
      if executionFd < 0: sleep(25)
    if executionFd < 0:
      raise newException(OmniError, "Project already has an active test process")
    if project.hasKey("card_inputs") and project["card_inputs"].hasKey("approval"):
      let approval = project["card_inputs"]["approval"]
      if currentSha(project) != field(approval, "source_sha") or
          gitChecked(@["status", "--porcelain"], field(project, "path")).len > 0 or
          canonicalPlanHash(safePath(field(approval, "output"), "plan.json")) != field(approval, "plan_sha256"):
        raise newException(OmniError, "Plan ou sources modifiés. Lancement refusé.")
    let manifest = spec["manifest"]
    let profile = field(spec, "profile")
    if profileVersion(root, profile) != field(spec, "profile_version"):
      raise newException(OmniError, "Environment profile changed; create a new campaign")
    let snapshot = snapshotEnvironment(root, project, manifest)
    if environmentFingerprint(snapshot.env) != field(spec, "environment_fingerprint"):
      raise newException(OmniError, "Effective environment changed; create a new campaign")
    let env = snapshot.env
    if project.hasKey("card_inputs"):
      env["TMUX"] = getEnv("TMUX")
      env["OMNITEST_SESSION"] = field(project["card_inputs"], "session")
      if project["card_inputs"].hasKey("approval") and
          flag(project["card_inputs"]["approval"], "recipe_kit"):
        env["OMNITEST_RECIPE_SECRET_SECTION"] = credentialSection(project)
    env["OMNITEST_ATTEMPT_ID"] = field(spec, "attempt_id")
    setProofEnvironment(env, project, parentDir(parentDir(directory)), field(spec, "attempt_id"))
    secrets = snapshot.secrets
    let unit = spec["unit"]
    if project.hasKey("card_inputs") and field(unit, "kind") == "prepare":
      for key in PackageNetwork:
        if existsEnv(key): env[key] = getEnv(key)
      if field(unit, "id") != "card-prepare":
        for key in keys(env):
          if env[key] in secrets: env[key] = ""
    # Preparation stays serial; test recipes may voluntarily fan out to
    # their frozen width. Never let a project override the host grant.
    let isPrepare = field(unit,"kind") == "prepare"
    let width = if isPrepare: 1 else: frozenTestWidth(project)
    let modelWidth = if isPrepare: 0 else: frozenModelWidth(project)
    metadata["capacity_waiting"] = %true
    metadata["parallelism"] = %width
    metadata["model_parallelism"] = %modelWidth
    writeJson(pidPath, metadata)
    let waitBegan = getMonoTime()
    while grant.tests.len == 0:
      if fileExists(field(spec, "stop_path")):
        writeJson(resultPath, workerResult(spec, "interrupted", started,
          int((getMonoTime() - began).inMilliseconds), reason = "Stopped while waiting for execution capacity"))
        return 2
      grant = tryCapacity(root,width,modelWidth)
      if grant.tests.len == 0: sleep(200)
    metadata["capacity_waiting"] = %false
    metadata["capacity_wait_ms"] = %int((getMonoTime() - waitBegan).inMilliseconds)
    writeJson(pidPath, metadata)
    # Legacy model runners check OMNITEST_PARALLELISM and forward all
    # descriptors via pass_fds. Preserve that contract, expose both lanes.
    env["OMNITEST_PARALLELISM"] = $(if modelWidth > 0: modelWidth else: width)
    env["OMNITEST_TEST_PARALLELISM"] = $width
    env["OMNITEST_MODEL_PARALLELISM"] = $modelWidth
    # This worker remains alive for the lifetime of the test.
    env["OMNITEST_LEASE_EXE"] = liveExecutablePath()
    env["OMNITEST_LEASE_STATE"] = root
    let capacitySlots = descriptors(grant)
    var leaseDescriptors, testDescriptors, modelDescriptors: seq[string]
    for fd in capacitySlots: leaseDescriptors.add $fd
    for fd in grant.tests: testDescriptors.add $fd
    for fd in grant.models: modelDescriptors.add $fd
    env["OMNITEST_CAPACITY_FDS"] = leaseDescriptors.join(",")
    env["OMNITEST_TEST_CAPACITY_FDS"] = testDescriptors.join(",")
    env["OMNITEST_MODEL_CAPACITY_FDS"] = modelDescriptors.join(",")

    let argv = strings(unit["argv"])
    if argv.len == 0:
      raise newException(OmniError, "Test command is empty")
    let cwd = safePath(field(project, "path"), field(unit, "cwd", "."))
    let executable = resolveExecutable(argv[0], cwd, env)
    let cargs = allocCStringArray(argv)
    defer: deallocCStringArray(cargs)
    var environmentValues: seq[string]
    for key, value in pairs(env): environmentValues.add(key & "=" & value)
    let cenv = allocCStringArray(environmentValues)
    defer: deallocCStringArray(cenv)

    # For cards, mask the stream before the first write to disk. A secret
    # spanning two writes is withheld until its boundary is unambiguous.
    let capture = project.hasKey("card_inputs")
    var stream = [-1.cint, -1.cint]
    var buffer = ""
    var diagnosticTail = ""
    var output: File
    defer:
      if output != nil: output.close()
      for fd in stream:
        if fd >= 0: discard posix.close(fd)
    if capture:
      output = open(field(spec, "log_path"), fmWrite)
      if posix.pipe(stream) != 0 or fcntl(stream[0], F_SETFL, O_NONBLOCK) < 0:
        raise newException(OmniError, "Impossible de préparer la sortie de la fiche.")
    var barrier: array[0..1, cint]
    if posix.pipe(barrier) != 0:
      raise newException(OmniError, "Cannot create test launch barrier")
    task = posix.fork()
    if task < 0:
      discard posix.close(barrier[0])
      discard posix.close(barrier[1])
      raise newException(OmniError, "Cannot start test process")
    if task == 0:
      discard posix.close(barrier[1])
      if posix.setsid() < 0: immediateExit(125)
      # The lock outlives this worker if it crashes while its child survives.
      discard fcntl(executionFd, F_SETFD, 0)
      for fd in capacitySlots:
        discard fcntl(fd, F_SETFD, 0)
      closeDescriptorsExcept(@[barrier[0], executionFd, stream[1]] & capacitySlots)
      var token: char
      var readCount: int
      while true:
        readCount = posix.read(barrier[0], addr token, 1)
        if readCount >= 0 or errno != EINTR: break
      discard posix.close(barrier[0])
      if readCount != 1 or token != 'G': immediateExit(125)
      if capture:
        let input = posix.open("/dev/null", O_RDONLY)
        if input < 0 or dup2(input, 0) < 0 or dup2(stream[1], 1) < 0 or dup2(stream[1], 2) < 0:
          immediateExit(125)
        discard posix.close(input)
        discard posix.close(stream[1])
      else: redirectToFile(field(spec, "log_path"))
      if posix.chdir(cwd.cstring) != 0: immediateExit(125)
      discard posix.execve(executable.cstring, cargs, cenv)
      immediateExit(127)

    discard posix.close(barrier[0])
    if capture:
      discard posix.close(stream[1])
      stream[1] = -1
    metadata["task_pid"] = %int(task)
    metadata["task_identity"] = %processIdentity(int(task))
    metadata["group"] = %int(task)
    # The child cannot execute the test until this identity is durable. A dead
    # worker closes the pipe; an unstarted child then exits without effects.
    try:
      writeJson(pidPath, metadata)
      var token = 'G'
      if posix.write(barrier[1], addr token, 1) != 1:
        raise newException(OmniError, "Test launch handoff failed")
    finally:
      discard posix.close(barrier[1])

    let timeout = max(1, number(unit, "timeout_seconds", 300))
    let taskBegan = getMonoTime()
    let deadline = getMonoTime() + initDuration(seconds = timeout)
    var timedOut = false
    var stopped = false
    var status: cint
    when defined(linux) and declared(wait4):
      var usage: Rusage
      var usageObserved = false
      proc collectTask(options: cint): Pid =
        result = posix.wait4(task, addr status, options, addr usage)
        if result == task: usageObserved = true
    else:
      proc collectTask(options: cint): Pid = posix.waitpid(task, status, options)
    while true:
      let waited = collectTask(WNOHANG)
      if waited == task:
        taskFinished = true
        break
      if waited < 0 and errno != EINTR:
        raise newException(OmniError, "Cannot collect test process status")
      if getMonoTime() >= deadline or fileExists(field(spec, "stop_path")):
        stopped = fileExists(field(spec, "stop_path"))
        timedOut = not stopped
        if not finishGroup(int(task)):
          releaseExecutionLock = false
          raise newException(OmniError, "Test process group would not terminate")
        while collectTask(0) < 0:
          if errno != EINTR: break
        taskFinished = true
        break
      if capture:
        if not drainOutput(stream[0], output, buffer, diagnosticTail, secrets):
          var descriptor = TPollfd(fd: stream[0], events: POLLIN)
          discard poll(addr descriptor, 1, 50)
      else: sleep(50)
    let taskElapsed = int((getMonoTime() - taskBegan).inMilliseconds)
    if not finishGroup(int(task)):
      releaseExecutionLock = false
      raise newException(OmniError, "Test descendants would not terminate")
    if capture: discard drainOutput(stream[0], output, buffer, diagnosticTail, secrets, true)
    let elapsed = int((getMonoTime() - began).inMilliseconds)
    var finalStatus = "failed"
    var exitCode = -1
    var signal = 0
    if WIFEXITED(status): exitCode = int(WEXITSTATUS(status))
    if WIFSIGNALED(status): signal = int(WTERMSIG(status))
    if stopped: finalStatus = "interrupted"
    elif timedOut: finalStatus = "timeout"
    elif signal != 0: finalStatus = "crashed"
    elif exitCode == 0: finalStatus = "passed"
    let receipt = workerResult(spec, finalStatus, started,
      elapsed, exitCode, signal,
      if stopped: "Campaign stopped by request" else: "")
    receipt["parallelism"] = %width
    receipt["model_parallelism"] = %modelWidth
    receipt["capacity_wait_ms"] = metadata["capacity_wait_ms"]
    receipt["execution_wall_ms"] = %taskElapsed
    when defined(linux) and declared(wait4):
      if usageObserved:
        receipt["cpu_user_ms"] = %(int64(usage.ru_utime.tv_sec) * 1000 + int64(usage.ru_utime.tv_usec) div 1000)
        receipt["cpu_system_ms"] = %(int64(usage.ru_stime.tv_sec) * 1000 + int64(usage.ru_stime.tv_usec) div 1000)
        receipt["peak_rss_bytes"] = %(int64(usage.ru_maxrss) * 1024)
        receipt["fs_input_blocks"] = %int64(usage.ru_inblock)
        receipt["fs_output_blocks"] = %int64(usage.ru_oublock)
    if finalStatus != "passed":
      if not capture:
        # Ordinary campaigns have their own private direct-to-file log. Read
        # only a bounded tail once the process and descendants have stopped.
        # Never pass free-form output to the receipt or the public report.
        let fd = posix.open(field(spec, "log_path").cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK or OpenNoFollow)
        if fd >= 0:
          defer: discard posix.close(fd)
          var info: Stat
          if fstat(fd, info) == 0 and S_ISREG(info.st_mode):
            if lseek(fd, max(Off(0), info.st_size - Off(4096)), SEEK_SET) >= 0:
              var chunk: array[4096, char]
              let count = posix.read(fd, addr chunk[0], chunk.len)
              if count > 0:
                diagnosticTail = newString(count)
                copyMem(addr diagnosticTail[0], addr chunk[0], count)
                diagnosticTail = redact(diagnosticTail, secrets)
      let diagnostic = runnerDiagnosticFromTail(diagnosticTail)
      if diagnostic.hasKey("code"):
        receipt["runner_reported_diagnostic"] = diagnostic["code"]
        receipt["runner_diagnostics"] = diagnostic
    writeJson(resultPath, receipt)
    result = if finalStatus == "passed": 0 else: 1
  except CatchableError as error:
    if task > 0:
      let cleaned = finishGroup(int(task))
      if not cleaned: releaseExecutionLock = false
      if not taskFinished and cleaned:
        var status: cint
        while posix.waitpid(task, status, 0) < 0:
          if errno != EINTR: break
    writeJson(resultPath, workerResult(spec, "blocked", started,
      int((getMonoTime() - began).inMilliseconds),
      reason = redact(error.msg, secrets)))
    result = 2
  finally:
    # Closing rather than unlocking also covers owned nested process groups
    # that deliberately retained the descriptors.
    releaseGrant(grant,false)
    if executionFd >= 0:
      if releaseExecutionLock: releaseLock(executionFd)
      else:
        # Closing, without LOCK_UN, leaves the shared open-file-description lock
        # with any surviving child; new campaigns cannot modify its checkout.
        discard posix.close(executionFd)

proc createRun*(root: string, store: Store, project: JsonNode,
                manifest: JsonNode, sha: string, card: JsonNode = nil): JsonNode =
  let id = newId("run")
  let directory = runDirectory(root, id)
  createDir(directory)
  var units = newJArray()
  for initial in initialUnits(manifest):
    let unit = clone(initial)
    unit["status"] = %"pending"
    unit["attempts"] = newJArray()
    units.add(unit)
  let profile = profileName(project, manifest)
  let snapshot = snapshotEnvironment(root, project, manifest)
  result = %*{"id": id, "project": field(project, "name"),
    "path": field(project, "path"), "source_sha": sha,
    "source_repository": field(project, "remote"),
    "source_snapshot": projectSnapshot(project),
    "status": "queued", "created_at": nowIso(), "updated_at": nowIso(),
    "manifest": clone(manifest), "manifest_digest": digest($manifest),
    "host": {"os": hostOS, "architecture": hostCPU},
    "omnitest_version": OmnitestVersion, "project_record": clone(project),
    "profile": profile, "profile_version": profileVersion(root, profile),
    "environment_fingerprint": environmentFingerprint(snapshot.env),
    "secrets_fingerprint": secretsFingerprint(snapshot.secrets),
    "units": units, "suites_expanded": false, "complete": false,
    "execution_complete": false,
    "publication": {"status": "pending"}}
  if card != nil: result["card"] = card
  result["parallelism"] = %frozenTestWidth(project)
  result["model_parallelism"] = %frozenModelWidth(project)
  # Freeze report semantics on creation, including ordinary campaigns.
  result["runner_diagnostics_version"] = %2
  persist(store, result, "campaign_created")

proc consumeResult(attempt: JsonNode): JsonNode =
  let path = field(attempt, "result_path")
  let context = "Durable attempt result " & field(attempt, "id")
  var info: Stat
  if posix.lstat(path.cstring, info) != 0:
    if errno == ENOENT: return newJNull()
    raise newException(OmniError, context & " cannot be inspected; replay refused")
  if not S_ISREG(info.st_mode):
    raise newException(OmniError, context & " is not a regular file; replay refused")
  var value: JsonNode
  try:
    value = readJson(path)
  except CatchableError:
    raise newException(OmniError, context & " cannot be read as JSON; replay refused")
  if value.kind != JObject:
    raise newException(OmniError, context & " must be a JSON object; replay refused")
  if field(value, "id") != field(attempt, "id"):
    raise newException(OmniError, context & " has an unexpected identity; replay refused")
  if field(value, "status") notin
      ["passed", "failed", "crashed", "timeout", "interrupted", "blocked"]:
    raise newException(OmniError, context & " has an invalid status; replay refused")
  for key in ["started_at", "finished_at"]:
    if not value.hasKey(key) or value[key].kind != JString or value[key].getStr.len == 0:
      raise newException(OmniError, context & " has invalid timing fields; replay refused")
  for key in ["duration_ms", "exit_code", "signal"]:
    if not value.hasKey(key) or value[key].kind != JInt:
      raise newException(OmniError, context & " has invalid outcome fields; replay refused")
  if number(value, "duration_ms") < 0 or number(value, "signal") < 0 or
      (field(value, "status") == "passed" and
       (number(value, "exit_code") != 0 or number(value, "signal") != 0)):
    raise newException(OmniError, context & " has inconsistent outcome fields; replay refused")
  value

proc stopOrphan(root: string, project: JsonNode, metadata: JsonNode) =
  if metadata.kind != JObject or field(metadata, "boot_id") != bootId(): return
  let group = number(metadata, "group")
  if group <= 1: return
  if not groupActive(group): return
  # Descendants may close inherited descriptors. An identity or inherited
  # non-secret marker, rather than a numeric PID alone, establishes ownership.
  if identityAlive(field(metadata, "task_identity")) or
      groupHasMarker(group, field(metadata, "attempt_id")):
    finishGroup(group)
  else:
    raise newException(OmniError,
      "An orphan process group has an ambiguous identity; refusing to signal or replay")

proc reconcileAttempt(root: string, project: JsonNode,
                      attempt: JsonNode): JsonNode =
  ## Result always wins over stale PID/state records. A launch permit and the
  ## per-attempt lock close the crash window between spawn and PID persistence.
  let directory = parentDir(field(attempt, "spec_path"))
  var began = getMonoTime()
  while true:
    let durable = consumeResult(attempt)
    if durable.kind != JNull: return durable
    let metadata = safeRead(field(attempt, "pid_path"))
    let workerIdentity = field(metadata, "worker_identity")
    let fd = tryLock(directory / "attempt.lock")
    if fd < 0:
      # An independent worker owns the attempt; never launch another one.
      if flag(metadata, "capacity_waiting") and identityAlive(workerIdentity):
        began = getMonoTime()
      if (getMonoTime() - began).inSeconds >
          int64(number(attempt, "timeout_seconds", 300) + 60):
        if workerIdentity.len > 0 and identityAlive(workerIdentity):
          discard posix.kill(Pid(number(metadata, "worker_pid")), SIGKILL)
        else:
          raise newException(OmniError, "Active attempt has no usable process identity")
      sleep(100)
      continue
    try:
      let racedResult = consumeResult(attempt)
      if racedResult.kind != JNull: return racedResult
      # An already launched worker may not yet have acquired its lock. Revoking
      # the permit while holding that lock makes its eventual start harmless.
      writeJson(directory / "permit.json", %*{"allowed": false})
      stopOrphan(root, project, metadata)
      var executionProbe = tryLock(workerLock(root, campaignLockKey(project)))
      let lockDeadline = getMonoTime() + initDuration(seconds = 2)
      while executionProbe < 0 and getMonoTime() < lockDeadline:
        sleep(25)
        executionProbe = tryLock(workerLock(root, campaignLockKey(project)))
      if executionProbe < 0:
        raise newException(OmniError,
          "Test descendants remain active; refusing to replay or modify checkout")
      releaseLock(executionProbe)
      return %*{"id": field(attempt, "id"), "status": "interrupted",
        "started_at": field(attempt, "started_at"), "finished_at": nowIso(),
        "exit_code": -1, "signal": 0,
        "reason": "Worker disappeared without a durable result"}
    finally:
      releaseLock(fd)

proc applyResult(unit: JsonNode, value: JsonNode) =
  let attempt = unit["attempts"][unit["attempts"].len - 1]
  for key, item in pairs(value): attempt[key] = clone(item)
  unit["status"] = %field(value, "status")
  if field(value, "status") in ["failed", "crashed", "timeout"]:
    unit["had_failure"] = %true

proc mayReplay(unit: JsonNode): bool =
  field(unit, "status") in ["interrupted", "crashed", "timeout", "failed"] and
    flag(unit, "replayable", true) and
    unit["attempts"].len < max(1, number(unit, "max_attempts", 1))

proc finishAttempt(root: string, store: Store, run, project, unit: JsonNode) =
  let attempt = unit["attempts"][unit["attempts"].len - 1]
  let value = reconcileAttempt(root, project, attempt)
  applyResult(unit, value)
  # Reap only if this controller was the original parent; resumed controllers
  # simply get ECHILD here, which does not affect the durable result.
  if number(attempt, "worker_pid") > 0:
    var status: cint
    discard posix.waitpid(Pid(number(attempt, "worker_pid")), status, WNOHANG)
  if mayReplay(unit): unit["status"] = %"pending"
  persist(store, run, "attempt_finished",
    %*{"unit": field(unit, "id"), "status": field(value, "status")})

proc executeUnit(root: string, store: Store, run, project, unit: JsonNode) =
  let attemptId = newId("attempt")
  let directory = runDirectory(root, field(run, "id")) / "attempts" / attemptId
  createDir(directory)
  let specPath = directory / "spec.json"
  let attempt = %*{"id": attemptId, "status": "dispatching",
    "started_at": nowIso(), "spec_path": specPath,
    "result_path": directory / "result.json", "pid_path": directory / "pid.json",
    "log_path": directory / "output.log",
    "timeout_seconds": number(unit, "timeout_seconds", 300)}
  let spec = %*{"attempt_id": attemptId, "project": clone(project),
    "manifest": clone(run["manifest"]), "unit": clone(unit),
    "profile": field(run, "profile"), "profile_version": field(run, "profile_version"),
    "environment_fingerprint": field(run, "environment_fingerprint"),
    "log_path": directory / "output.log",
    "stop_path": runDirectory(root, field(run, "id")) / "stop.request"}
  writeJson(specPath, spec)
  writeJson(directory / "permit.json", %*{"allowed": true})
  unit["attempts"].add(attempt)
  unit["status"] = %"running"
  persist(store, run, "attempt_dispatching", %*{"unit": field(unit, "id"), "attempt": attemptId})
  let pid = if run.hasKey("card"):
      startCardWorker(root, field(run["card"], "session"), specPath)
    else: spawnDetached(root, @["__worker", specPath], directory / "worker.log")
  attempt["worker_pid"] = %pid
  attempt["worker_identity"] = %processIdentity(pid)
  attempt["status"] = %"running"
  persist(store, run)
  # Give this newly spawned process its launch opportunity. Recovery instead
  # uses its permit/lock protocol and never assumes that spawn was acknowledged.
  let handoffDeadline = getMonoTime() + initDuration(seconds = 5)
  while not fileExists(directory / "pid.json") and
      not fileExists(directory / "result.json") and getMonoTime() < handoffDeadline:
    if not identityAlive(field(attempt, "worker_identity")): break
    sleep(20)
  finishAttempt(root, store, run, project, unit)

proc dependencyState(run, unit: JsonNode): tuple[ready, blocked: bool, reason: string] =
  result.ready = true
  for dependency in strings(unit["depends_on"]):
    var found = false
    for other in run["units"]:
      if field(other, "id") == dependency or field(other, "suite_id") == dependency:
        found = true
        let status = field(other, "status")
        if not isUnitTerminal(status): result.ready = false
        elif status != "passed":
          return (false, true, "Prerequisite did not pass: " & dependency)
    if not found:
      return (false, true, "Unknown prerequisite: " & dependency)

proc validateFrozenEnvironment(root: string, run, project: JsonNode) =
  if currentSha(project) != field(run, "source_sha") or
      projectSnapshot(project) != field(run, "source_snapshot"):
    raise newException(OmniError, "Source checkout changed; resume refused, create a new campaign")
  if profileVersion(root, field(run, "profile")) != field(run, "profile_version"):
    raise newException(OmniError, "Environment profile changed; resume refused, create a new campaign")
  if environmentFingerprint(root, project, run["manifest"]) != field(run, "environment_fingerprint"):
    raise newException(OmniError, "Effective environment changed; resume refused, create a new campaign")

proc executeStage(root: string, store: Store, run, project: JsonNode, prepareOnly: bool) =
  while true:
    reapChildren()
    if fileExists(runDirectory(root, field(run, "id")) / "stop.request"):
      raise newException(OmniError, "Campaign stopped by request")
    var pending = 0
    var progressed = false
    let stop = run.hasKey("card") and flag(run["card"], "stop_on_error")
    var halted = false
    for unit in run["units"]:
      if fileExists(runDirectory(root, field(run, "id")) / "stop.request"):
        raise newException(OmniError, "Campaign stopped by request")
      if stop and field(unit, "status") in ["failed", "timeout", "crashed", "blocked", "interrupted"]:
        halted = true
      if (field(unit, "kind") == "prepare") != prepareOnly: continue
      if field(unit, "status") != "pending": continue
      if halted:
        unit["status"] = %"blocked"
        unit["reason"] = %"stop_on_error"
        persist(store, run, "stopped_after_error", %*{"unit": field(unit, "id")})
        continue
      inc pending
      let dependency = dependencyState(run, unit)
      if dependency.blocked:
        unit["status"] = %"blocked"
        unit["reason"] = %dependency.reason
        persist(store, run, "unit_blocked", %*{"unit": field(unit, "id")})
        progressed = true
      elif dependency.ready:
        validateFrozenEnvironment(root, run, project)
        if field(unit, "kind") == "prepare" and restorePreparation(root, run, project, unit):
          persist(store, run, "preparation_cache_hit", %*{"unit": field(unit, "id")})
        else:
          executeUnit(root, store, run, project, unit)
          validateFrozenEnvironment(root, run, project)
          if field(unit, "kind") == "prepare" and field(unit, "status") == "passed":
            rememberPreparation(root, run, project, unit)
        progressed = true
      if stop and field(unit, "status") notin ["passed", "pending"]: halted = true
    if pending == 0: break
    if not progressed:
      for unit in run["units"]:
        if (field(unit, "kind") == "prepare") == prepareOnly and field(unit, "status") == "pending":
          unit["status"] = %"blocked"
          unit["reason"] = %"Unresolved or cyclic prerequisites"
      persist(store, run, "dependencies_blocked")
      break

proc expandSuites(root: string, store: Store, run, project: JsonNode) =
  if flag(run, "suites_expanded"): return
  let manifest = run["manifest"]
  let env = buildEnvironment(root, project, manifest)
  if environmentFingerprint(env) != field(run, "environment_fingerprint"):
    raise newException(OmniError, "Effective environment changed; create a new campaign")
  for suite in manifest["suites"]:
    let placeholder = %*{"id": field(suite, "id"), "suite_id": field(suite, "id"),
      "kind": "test", "depends_on": clone(suite["depends_on"]), "attempts": [],
      "optional": flag(suite, "optional")}
    var blocked = flag(run, "toolchains_blocked")
    for dependency in strings(suite["depends_on"]):
      for unit in run["units"]:
        if field(unit, "id") == dependency and field(unit, "kind") == "prepare" and
            field(unit, "status") != "passed":
          blocked = true
    if blocked:
      placeholder["status"] = %"blocked"
      placeholder["reason"] = %(if flag(run, "toolchains_blocked"):
        "Required toolchain is unavailable or has a different version"
        else: "Preparation did not pass")
      run["units"].add(placeholder)
      continue
    try:
      validateFrozenEnvironment(root, run, project)
      let expanded = expandSuite(suite, field(project, "path"), env,
        runDirectory(root, field(run, "id")))
      if expanded.len == 0:
        raise newException(OmniError, "Suite collected no test units")
      for unit in expanded:
        unit["status"] = %"pending"
        unit["attempts"] = newJArray()
        run["units"].add(unit)
      validateFrozenEnvironment(root, run, project)
    except CatchableError as error:
      placeholder["status"] = %"blocked"
      placeholder["reason"] = %safeError(root, project, manifest, error.msg)
      run["units"].add(placeholder)
  run["suites_expanded"] = %true
  persist(store, run, "suites_expanded")

proc preflightToolchains(root: string, store: Store, run, project: JsonNode) =
  let env = buildEnvironment(root, project, run["manifest"])
  if environmentFingerprint(env) != field(run, "environment_fingerprint"):
    raise newException(OmniError, "Effective environment changed; create a new campaign")
  let checks = checkToolchains(field(project, "path"), run["manifest"], env)
  run["toolchains"] = checks
  run["toolchains_blocked"] = %(not flag(checks, "ok"))
  if flag(run, "toolchains_blocked"):
    for unit in run["units"]:
      if field(unit, "kind") == "test" and field(unit, "status") == "pending":
        unit["status"] = %"blocked"
        unit["reason"] = %"Required toolchain is unavailable or has a different version"
  persist(store, run, "toolchains_checked")

proc outcome(run: JsonNode): string =
  var blocked = false
  var interrupted = false
  var requiredTests = 0
  for unit in run["units"]:
    if flag(unit, "optional"): continue
    if field(unit, "kind") == "test": inc requiredTests
    let status = field(unit, "status")
    if run.hasKey("card") and run["card"].hasKey("plan_sha256") and status == "failed" and
        unit["attempts"].len > 0 and number(unit["attempts"][unit["attempts"].len-1], "exit_code") == 2:
      return "blocked"
    if run.hasKey("card") and field(unit, "kind") == "prepare" and status != "passed":
      return "blocked"
    if status in ["failed", "crashed", "timeout"] or flag(unit, "had_failure"):
      return "failed"
    if status == "interrupted": interrupted = true
    elif status != "passed": blocked = true
  if interrupted: return "interrupted"
  if blocked or requiredTests == 0: return "blocked"
  "passed"

proc finalize(root: string, store: Store, run, project: JsonNode) =
  reapChildren()
  if not flag(run, "execution_complete"):
    # A resumable campaign must retain its workspace and cannot publish an
    # immutable report under the same ID before all work is resolved.
    run["cleanup_status"] = %"pending_resume"
    run["publication"] = %*{"status": "pending", "reason": "Campaign remains resumable"}
    discard writeReports(root, run)
    run["complete"] = %true
    persist(store, run)
    return
  if not flag(run, "cleanup_done"):
    # A terminal campaign may be resumed just to publish. Never clean a checkout
    # that has since been edited or moved to another revision.
    if currentSha(project) == field(run, "source_sha") and
        projectSnapshot(project) == field(run, "source_snapshot"):
      let fd = tryLock(workerLock(root, campaignLockKey(project)))
      if fd < 0:
        run["cleanup_status"] = %"blocked_active_worker"
      else:
        try:
          cleanProject(project, run["manifest"])
          run["cleanup_status"] = %"complete"
          run["cleanup_done"] = %true
        finally:
          releaseLock(fd)
    else:
      run["cleanup_status"] = %"skipped_source_changed"
    persist(store, run)
  discard writeReports(root, run)
  let config = loadConfig(root)
  if flag(config, "auto_publish", true) and flag(run["manifest"]["publication"], "enabled", true):
    try:
      run["publication"] = publishRun(root, run)
    except CatchableError as error:
      run["publication"] = %*{"status": "pending", "reason":
        safeError(root, project, run["manifest"], error.msg)}
  else:
    run["publication"] = %*{"status": "disabled"}
  # A worker can commit its result just before releasing its execution lock.
  # Retain finalization work if that short handoff races the cleanup attempt.
  run["complete"] = %(field(run, "cleanup_status") != "blocked_active_worker")
  persist(store, run)

proc abandonCampaign*(root: string, store: Store, runId: string): JsonNode =
  ## Explicit terminal decision, never a stop signal, retry or cleanup.
  ## Require the exact existing run and both normal ownership locks.
  let initial = getRun(store, runId)
  if initial.kind == JNull:
    raise newException(OmniError, "Unknown campaign ID; use omnitest status")
  if initial.hasKey("native"):
    raise newException(OmniError, "Native campaign abandonment requires its adapter contract")
  let key = if initial.hasKey("project_record"): campaignLockKey(initial["project_record"])
    else: field(initial,"project")
  let owner = acquireLock(projectLock(root, key))
  defer: releaseLock(owner)
  let worker = acquireLock(workerLock(root, key))
  defer: releaseLock(worker)
  result = getRun(store, runId)
  if flag(result, "abandoned"):
    return
  if field(result, "status") != "interrupted" or not flag(result, "complete") or
      flag(result, "execution_complete") or identityAlive(field(result, "controller_identity")):
    raise newException(OmniError, "Campaign is not a settled, resumable interruption; stop and inspect status first")
  for unit in result["units"]:
    if field(unit, "status") in ["running", "dispatching"]:
      raise newException(OmniError, "Unreconciled test attempt; abandonment refused")
    for attempt in unit["attempts"]:
      if field(attempt, "status") in ["running", "dispatching"]:
        raise newException(OmniError, "Unreconciled test attempt; abandonment refused")
  for unit in result["units"]:
    if field(unit, "status") == "pending":
      unit["status"] = %"blocked"
      unit["reason"] = %"abandoned_by_operator"
  result["abandoned"] = %true
  result["abandoned_at"] = %nowIso()
  result["reason"] = %"Campaign abandoned by operator; no replay"
  result["execution_complete"] = %true
  result["cleanup_status"] = %"preserved_abandoned"
  result["publication"] = %*{"status": "pending", "reason": "Abandoned campaign report"}
  # Seal the decision before report generation. Publication failure cannot
  # reopen the plan or hide its existing receipts; publish can be retried.
  persist(store, result, "campaign_abandoned")
  try:
    discard writeReports(root, result)
    if flag(loadConfig(root), "auto_publish", true) and
        flag(result["manifest"]["publication"], "enabled", true):
      result["publication"] = publishRun(root, result)
    else:
      result["publication"] = %*{"status": "disabled"}
  except CatchableError:
    result["publication"] = %*{"status": "pending",
      "reason": "Abandoned campaign evidence retained; retry omnitest publish"}
  persist(store, result)

proc runCampaign*(root: string, runId: string): int =
  let store = openStore(root)
  defer: storage.close(store)
  let initial = getRun(store, runId)
  if initial.kind == JNull:
    raise newException(OmniError, "Unknown campaign: " & runId)
  let key = if initial.hasKey("project_record"): campaignLockKey(initial["project_record"])
    else: field(initial,"project")
  let fd = acquireLock(projectLock(root, key))
  defer: releaseLock(fd)
  # Another controller may have finished between the first read and flock.
  # Only the state read while holding this lock can authorize an execution.
  let run = getRun(store, runId)
  let project = if run.hasKey("project_record"): run["project_record"]
                else: getProject(store, field(run, "project"))
  if project.kind == JNull:
    raise newException(OmniError, "Campaign project is unavailable")
  if flag(run, "execution_complete") and flag(run, "complete"):
    return if field(run, "status") == "passed": 0 else: 1
  run["controller_pid"] = %int(getpid())
  run["controller_identity"] = %processIdentity(int(getpid()))
  if flag(run, "execution_complete"):
    persist(store, run, "finalization_resumed")
    finalize(root, store, run, project)
    return if field(run, "status") == "passed": 0 else: 1
  run["status"] = %"running"
  run["complete"] = %false
  persist(store, run, "controller_started")
  try:
    # Reconcile before validating source/profile: a surviving worker must first
    # be accounted for, even when external edits make further work inadmissible.
    for unit in run["units"]:
      if field(unit, "status") in ["running", "dispatching"] and unit["attempts"].len > 0:
        finishAttempt(root, store, run, project, unit)
    validateFrozenEnvironment(root, run, project)
    executeStage(root, store, run, project, true)
    preflightToolchains(root, store, run, project)
    expandSuites(root, store, run, project)
    executeStage(root, store, run, project, false)
    validateFrozenEnvironment(root, run, project)
    run["status"] = %outcome(run)
    let interruptedPlan = run.hasKey("card") and run["card"].hasKey("plan_sha256") and
      field(run, "status") == "interrupted"
    run["execution_complete"] = %(not interruptedPlan)
    run["finished_at"] = %nowIso()
    persist(store, run, "campaign_finished", %*{"status": field(run, "status")})
  except CatchableError as error:
    run["status"] = %"interrupted"
    run["reason"] = %safeError(root, project, run["manifest"], error.msg)
    run["finished_at"] = %nowIso()
    persist(store, run, "campaign_interrupted")
  finalize(root, store, run, project)
  if field(run, "status") == "passed": 0 else: 1
