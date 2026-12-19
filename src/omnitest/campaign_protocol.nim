## Versioned, file based protocol for native campaign adapters.
## The adapter owns its business ledger. Transport never interprets process exit
## zero as a test result, repeats a business operation, or reads provider keys.
import std/[os, json, strutils, strtabs]
import posix
import ./common, ./proof_depth

const NativeProtocol* = "omnitest-native-campaign/1"
const NativeOperations* = ["describe", "plan", "prepare", "start", "status",
  "reconcile", "resume", "stop", "export", "publish"]

type NativeProtocolError* = object of OmniError
  code*: string
  retryable*: bool

proc protocolFailure(code, message: string, retryable = false) {.noreturn.} =
  var error = newException(NativeProtocolError, message)
  error.code = code
  error.retryable = retryable
  raise error

proc validProtocolId*(value: string): bool =
  if value.len == 0 or value.len > 240 or value in [".", ".."]: return false
  for character in value:
    if character notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}: return false
  true

proc validHex*(value: string, length: int): bool =
  if value.len != length: return false
  for character in value:
    if character notin {'a'..'f', 'A'..'F', '0'..'9'}: return false
  true

proc readProtocolJson*(path: string): JsonNode =
  ## Open and inspect the same descriptor; a FIFO, device or directory must not
  ## turn an observation/recovery command into an unbounded read.
  let descriptor = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK)
  if descriptor < 0:
    protocolFailure("unreadable_receipt", "Native protocol receipt is unavailable; evidence was preserved")
  defer: discard posix.close(descriptor)
  var info: Stat
  if fstat(descriptor, info) != 0 or not S_ISREG(info.st_mode):
    protocolFailure("invalid_receipt", "Native protocol receipt must be a regular JSON file")
  var data = ""
  var buffer: array[8192, char]
  while true:
    let count = posix.read(descriptor, addr buffer[0], buffer.len)
    if count < 0:
      if errno == EINTR: continue
      protocolFailure("unreadable_receipt", "Native protocol receipt could not be read")
    if count == 0: break
    if data.len + count > 8 * 1024 * 1024:
      protocolFailure("invalid_receipt", "Native protocol receipt exceeds its size limit")
    let previous = data.len
    data.setLen(previous + count)
    copyMem(addr data[previous], addr buffer[0], count)
  try: result = parseJson(data)
  except CatchableError:
    protocolFailure("invalid_receipt", "Native protocol receipt contains invalid JSON; it was preserved")
  if result.kind != JObject:
    protocolFailure("invalid_receipt", "Native protocol receipt must contain an object")

proc nativeProtocolEnvironment*(): StringTableRef =
  ## A tmux server and a protocol adapter receive only the control baseline.
  ## Project credentials are loaded by the native runner at its live boundary.
  result = newStringTable(modeCaseSensitive)
  for name in ["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR"]:
    if existsEnv(name): result[name] = getEnv(name)
  if not result.hasKey("PATH"): result["PATH"] = "/usr/local/bin:/usr/bin:/bin"
  result["PYTHONDONTWRITEBYTECODE"] = "1"
  result["PYTHONUNBUFFERED"] = "1"

proc canonicalPlanHash*(path: string): string =
  # Match NimAgent's Python JSON canonicalization, including Unicode escaping
  # and floating point representation. This fixed isolated standard-library
  # program reads one bounded regular plan; no project code or keys are loaded.
  const script = """import hashlib,json,os,stat,sys
fd=os.open(sys.argv[1],os.O_RDONLY|os.O_NONBLOCK|os.O_NOFOLLOW)
with os.fdopen(fd,'rb') as stream:
    info=os.fstat(stream.fileno())
    if not stat.S_ISREG(info.st_mode) or info.st_size>8388608: raise ValueError()
    data=stream.read(8388609)
    if len(data)>8388608: raise ValueError()
    value=json.loads(data)
print(hashlib.sha256(json.dumps(value,sort_keys=True,separators=(',',':'),allow_nan=False).encode()).hexdigest())
"""
  let checked = runCmd(@["python3", "-I", "-S", "-c", script, path],
    env = nativeProtocolEnvironment(), timeoutSec = 15)
  result = checked.output.strip
  if checked.code != 0 or not validHex(result, 64):
    raise newException(OmniError, "Impossible de vérifier l’empreinte SHA-256 du plan JSON.")

proc nativeRequest*(run: JsonNode, operation: string): JsonNode =
  if operation notin NativeOperations:
    protocolFailure("unsupported_operation", "Unsupported native campaign operation")
  if not run.hasKey("native") or run["native"].kind != JObject:
    protocolFailure("invalid_run", "Campaign has no native execution record")
  let native = run["native"]
  let campaign = native["campaign"]
  let id = common.getStr(run, "id")
  if not validProtocolId(id): protocolFailure("invalid_run", "Invalid native run identifier")
  result = %*{"protocol": NativeProtocol, "operation": operation,
    "adapter": common.getStr(native, "adapter", common.getStr(campaign, "adapter")),
    "request_id": newId("request"), "campaign_request_id": common.getStr(campaign, "request_id"),
    "run_id": id, "source_sha": common.getStr(native, "source_sha", common.getStr(run, "source_sha")),
    "generation": getInt(native, "generation"),
    "resume_requested": getBool(native, "resume_requested"),
    "publication_enabled": getBool(run["manifest"]["publication"], "enabled", true) and
      common.getStr(campaign, "publication", "native_with_central_index") == "native_with_central_index" and
      (operation in ["export", "publish"] or getBool(native, "auto_publish", true)),
    "parameters": campaign["parameters"], "bindings": native["bindings"],
    "execution": native["execution"]}
  for field in ["native_campaign_id", "plan_sha256"]:
    let value = common.getStr(native, field)
    result[field] = if value.len > 0: %value else: newJNull()
  if operation notin ["describe", "status"]:
    result["idempotency_key"] = %(id & ":" & operation & ":" & $getInt(native, "generation"))
  if native.hasKey("authorization"):
    result["authorization"] = native["authorization"]
  if native.hasKey("ownership"):
    result["ownership"] = native["ownership"]

proc safeErrorCode(node: JsonNode): string =
  result = common.getStr(node, "code", "adapter_refused")
  if result notin ["adapter_refused", "unsupported_operation", "unsupported_protocol",
      "missing_binding", "invalid_binding", "authorization_required", "authorization_mismatch",
      "source_mismatch", "plan_mismatch", "budget_exhausted", "parent_conflict",
      "active_process", "unsafe_publication", "missing_preflight", "invalid_harness",
      "native_refused", "publication_pending", "uncertain_requests", "historical_checkout_missing",
      "runner_changed", "invalid_receipt", "state_conflict", "internal_error",
      "missing_credentials", "unsupported_parameter", "identity_mismatch", "paused",
      "original_interpreter_missing", "publication_conflict", "invalid_authorization",
      "unsafe_stop", "ownership_conflict", "generation_revoked", "invalid_native_state",
      "no_publish_unsupported"]:
    result = "adapter_refused"

proc validateNativeResponse*(request, response: JsonNode): JsonNode =
  if response.isNil or response.kind != JObject:
    protocolFailure("invalid_response", "Native adapter response must be an object")
  if common.getStr(response, "protocol") != NativeProtocol:
    protocolFailure("unsupported_protocol", "Native adapter protocol version is unsupported")
  for key in ["request_id", "operation"]:
    if common.getStr(response, key) != common.getStr(request, key):
      protocolFailure("identity_mismatch", "Native adapter response belongs to a different request")
  if common.getStr(response, "adapter") != common.getStr(request, "adapter"):
    protocolFailure("identity_mismatch", "Native adapter identity differs from the frozen campaign")
  for key in ["run_id", "native_campaign_id", "plan_sha256"]:
    let expected = common.getStr(request, key)
    if expected.len > 0 and common.getStr(response, key) != expected:
      protocolFailure("identity_mismatch", "Native adapter campaign identity does not match; action blocked")
  # Planning may adopt a previously created native campaign whose operator
  # checkout differs from the discovery checkout. The adapter verifies its
  # lineage and local authorization. All later operations use that frozen SHA.
  let planned = common.getStr(request, "native_campaign_id").len > 0
  if planned and common.getStr(response, "source_sha") != common.getStr(request, "source_sha"):
    protocolFailure("identity_mismatch", "Native adapter source revision differs from the frozen campaign")
  if request.hasKey("idempotency_key") and
      common.getStr(response, "idempotency_key") != common.getStr(request, "idempotency_key"):
    protocolFailure("identity_mismatch", "Native adapter response has a different idempotency key")
  if not response.hasKey("ok") or response["ok"].kind != JBool:
    protocolFailure("invalid_response", "Native adapter response has no boolean outcome")
  if not response["ok"].getBool:
    let error = if response.hasKey("error") and response["error"].kind == JObject:
      response["error"] else: newJObject()
    let code = safeErrorCode(error)
    # A delegated credential reader means arbitrary exception text cannot be
    # safely masked here, including after a key rotation. Expose a stable code.
    protocolFailure(code, "Native operation " & common.getStr(request, "operation") &
      " refused (" & code & "); inspect doctor and the native receipts", getBool(error, "retryable"))
  if not response.hasKey("data") or response["data"].kind != JObject:
    protocolFailure("invalid_response", "Native adapter response has no structured data")
  if common.getStr(request, "operation") in ["plan", "prepare", "start", "resume", "stop", "export", "publish", "reconcile"]:
    if not validProtocolId(common.getStr(response, "native_campaign_id")) or
        not validHex(common.getStr(response, "plan_sha256"), 64) or
        not (validHex(common.getStr(response, "source_sha"), 40) or
             validHex(common.getStr(response, "source_sha"), 64)):
      protocolFailure("invalid_identity", "Native adapter did not return valid frozen campaign identities")
  response

proc executablePath(command, cwd: string, env: StringTableRef): string =
  if command.contains('/'):
    result = if command.isAbsolute: command else: absolutePath(command, cwd)
    if posix.access(result.cstring, X_OK) != 0:
      protocolFailure("missing_adapter", "Native adapter executable is unavailable")
  else:
    for entry in env.getOrDefault("PATH", "/usr/bin:/bin").split(':'):
      let candidate = (if entry.len == 0: cwd elif entry.isAbsolute: entry else: absolutePath(entry, cwd)) / command
      if fileExists(candidate) and posix.access(candidate.cstring, X_OK) == 0:
        return candidate
    protocolFailure("missing_adapter", "Native adapter executable is unavailable; run omnitest doctor")

proc nativeExecutionIdentity*(execution: JsonNode): JsonNode =
  ## Freeze the interpreter and any literal file arguments. No shell is used.
  let cwd = common.getStr(execution, "repository")
  let argv = if execution.hasKey("argv"): strings(execution["argv"]) else: @[]
  if cwd.len == 0 or not cwd.isAbsolute or not dirExists(cwd) or argv.len == 0:
    protocolFailure("invalid_execution", "Native execution checkout or adapter command is unavailable")
  let env = nativeProtocolEnvironment()
  var files = @[executablePath(argv[0], cwd, env)]
  for argument in argv[1..^1]:
    if argument.len > 0 and argument[0] != '-':
      let candidate = if argument.isAbsolute: argument else: absolutePath(argument, cwd)
      if fileExists(candidate) and candidate notin files: files.add candidate
  result = newJArray()
  for path in files:
    let checksum = runCmd(@["sha256sum", "--", path], env = env, timeoutSec = 30)
    let parts = checksum.output.splitWhitespace
    if checksum.code != 0 or parts.len == 0 or not validHex(parts[0], 64):
      protocolFailure("identity_unavailable", "Cannot identify the native adapter executable")
    result.add %*{"path": path, "sha256": parts[0].toLowerAscii}

proc callNativeAdapter*(root: string, run: JsonNode, operation: string,
                        timeoutSeconds = 120): JsonNode =
  if run["native"].hasKey("capabilities") and operation != "describe" and
      not getBool(run["native"]["capabilities"], operation):
    protocolFailure("unsupported_operation", "Native adapter does not support " & operation)
  let request = nativeRequest(run, operation)
  let execution = if run["native"].hasKey("adapter_execution"):
    run["native"]["adapter_execution"] else: request["execution"]
  let cwd = common.getStr(execution, "repository")
  let argv = if execution.hasKey("argv"): strings(execution["argv"]) else: @[]
  if cwd.len == 0 or not cwd.isAbsolute or not dirExists(cwd) or argv.len == 0:
    protocolFailure("invalid_execution", "Native execution checkout or adapter command is unavailable")
  for argument in argv:
    if '\0' in argument: protocolFailure("invalid_execution", "Invalid native adapter argument")
  let identity = nativeExecutionIdentity(execution)
  if execution.hasKey("identity") and execution["identity"] != identity:
    protocolFailure("adapter_changed", "Native adapter or interpreter changed; restore the frozen execution environment")
  let directory = safePath(root / "runs", common.getStr(run, "id") & "/protocol/" & common.getStr(request, "request_id"))
  let requestPath = directory / "request.json"
  let responsePath = directory / "response.json"
  writeJson(requestPath, request)
  # Output is private transport noise, never a result, diagnostic or public log.
  # A nonzero process exit may still carry a valid terminal business response.
  let env = nativeProtocolEnvironment()
  if operation in ["prepare", "start", "resume", "stop"] and
      not getBool(run, "execution_complete") and run.hasKey("project_record"):
    setProofEnvironment(env, run["project_record"], parentDir(parentDir(directory)), "native")
  let process = runCmd(argv & @["--request", requestPath, "--response", responsePath],
    cwd, env, timeoutSeconds)
  if not fileExists(responsePath):
    let code = if process.code == 124: "adapter_timeout" else: "missing_response"
    protocolFailure(code, "Native adapter stopped without a durable response; reconcile before continuing", true)
  validateNativeResponse(request, readProtocolJson(responsePath))
