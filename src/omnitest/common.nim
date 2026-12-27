## Shared filesystem, process and configuration primitives. Linux is the initial target.
import std/[os, osproc, streams, json, strutils, strtabs, times, monotimes, sha1, sysrand]
import posix

type
  OmniError* = object of CatchableError
  LockBusyError* = object of OmniError

const OmnitestVersion* = "0.7.2"
# Fixed, project-independent self-reported refusal categories. A process may
# claim a category, but never publish arbitrary diagnostic text from its log.
const RunnerDiagnosticPrefix* = "OMNITEST_DIAGNOSTIC_V1="
const RunnerDiagnosticV2Prefix* = "OMNITEST_DIAGNOSTIC_V2="
const RunnerDiagnosticCodes* = ["configuration", "source", "plan", "preparation",
  "authorization", "accounting", "credentials", "availability", "execution",
  "evidence", "reporting", "internal", "execution_unqualified", "interrupted",
  "credential_file_permissions", "credential_file_unreadable", "credential_section_missing",
  "credential_key_missing", "credential_environment_conflict", "credential_configuration",
  "availability_credentials_rejected", "availability_model_not_found", "availability_http_error",
  "availability_unverified", "availability_metadata_invalid",
  "inference_pool_unavailable"]
const RunnerDiagnosticPhases* = ["configuration", "source", "plan", "preparation",
  "authorization", "accounting", "credentials", "availability", "execution",
  "evidence", "reporting", "internal", "inference_resource"]

# A typed public projection shared by ingestion and publication. Unknown
# fields are discarded, not merely redacted. State is self-reported.
proc runnerDiagnosticProjection*(node: JsonNode): JsonNode =
  result = newJObject()
  if node == nil or node.kind != JObject or not node.hasKey("code") or
      node["code"].kind != JString or node["code"].getStr notin RunnerDiagnosticCodes:
    return
  result["code"] = node["code"]
  if node.hasKey("phase") and node["phase"].kind == JString and
      node["phase"].getStr in RunnerDiagnosticPhases:
    result["phase"] = node["phase"]
  for field in ["authorization", "ledger", "credentials", "availability"]:
    if node.hasKey(field) and node[field].kind == JString and
        node[field].getStr in ["verified", "configured", "rejected", "unverified", "not_checked"]:
      result[field] = node[field]
  if result.hasKey("ledger") and result["ledger"].getStr == "verified" and
      node.hasKey("reserved_posts") and node["reserved_posts"].kind == JInt and
      node["reserved_posts"].getBiggestInt >= 0 and
      node["reserved_posts"].getBiggestInt <= 1_000_000_000:
    result["reserved_posts"] = node["reserved_posts"]
  if node.hasKey("http_status") and node["http_status"].kind == JInt and
      node["http_status"].getBiggestInt >= 100 and node["http_status"].getBiggestInt <= 599:
    result["http_status"] = node["http_status"]

proc runnerDiagnosticFromTail*(tail: string): JsonNode =
  ## The final V1 marker remains backward compatible. V2, when present,
  ## must be the immediately preceding line and match its code.
  result = newJObject()
  let lines = tail.strip(chars = {'\r', '\n'}).splitLines()
  if lines.len == 0 or not lines[^1].startsWith(RunnerDiagnosticPrefix): return
  let code = lines[^1][RunnerDiagnosticPrefix.len..^1]
  if code notin RunnerDiagnosticCodes: return
  result["code"] = %code
  if lines.len >= 2 and lines[^2].startsWith(RunnerDiagnosticV2Prefix):
    let payload = lines[^2][RunnerDiagnosticV2Prefix.len..^1]
    if payload.len > 2048: return
    try:
      let projected = runnerDiagnosticProjection(parseJson(payload))
      if projected.hasKey("code") and projected["code"].getStr == code:
        result = projected
    except CatchableError: discard

const PackageNetwork* = ["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy",
  "no_proxy", "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE", "PIP_CERT", "PIP_CACHE_DIR"]

proc cFlock(fd, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}
const LockExclusive = 2.cint
const LockNonblock = 4.cint
const LockUnlock = 8.cint

proc getStr*(node: JsonNode, key: string, fallback = ""): string =
  if node != nil and node.kind == JObject and node.hasKey(key) and node[key].kind == JString:
    node[key].getStr
  else: fallback

proc getInt*(node: JsonNode, key: string, fallback = 0): int =
  if node != nil and node.kind == JObject and node.hasKey(key) and node[key].kind == JInt:
    node[key].getInt
  else: fallback

proc getBool*(node: JsonNode, key: string, fallback = false): bool =
  if node != nil and node.kind == JObject and node.hasKey(key) and node[key].kind == JBool:
    node[key].getBool
  else: fallback

proc strings*(node: JsonNode): seq[string] =
  if node == nil or node.kind == JNull: return @[]
  if node.kind != JArray: raise newException(OmniError, "Expected an array of strings")
  for item in node:
    if item.kind != JString: raise newException(OmniError, "Expected an array of strings")
    result.add item.getStr

proc digest*(text: string): string = ($secureHash(text)).toLowerAscii
proc nowIso*(): string = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")

proc newId*(prefix = "run"): string =
  var entropy: array[8, byte]
  if not urandom(entropy): raise newException(OmniError, "Cannot obtain random campaign identity")
  result = prefix & "-" & now().utc.format("yyyyMMdd'T'HHmmss") & "-"
  for b in entropy: result.add toHex(b, 2).toLowerAscii

proc stateRoot*(): string =
  absolutePath(expandTilde(getEnv("OMNITEST_HOME", getHomeDir() / ".local/state/omnitest")))

proc privateDir(path: string) =
  if path.len == 0 or '\0' in path:
    raise newException(OmniError, "Invalid state directory path")
  if fileExists(path) and not dirExists(path):
    raise newException(OmniError, "Expected a state directory, but a file exists at: " & path)
  try:
    createDir(path)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
  except OSError:
    raise newException(OmniError,
      "Cannot prepare state directory; check the path and permissions: " & path)

proc ensureState*(root: string) =
  privateDir(root)
  for part in ["runs", "profiles", "locks", "cache", "publish"]:
    privateDir(root / part)

proc syncPath(path: string, directory = false) =
  let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC)
  if fd < 0: raise newException(OmniError, "Cannot open durable state for sync: " & path)
  defer: discard posix.close(fd)
  if fsync(fd) != 0:
    raise newException(OmniError, "Cannot sync durable state: " & path)

proc writePrivateText*(path, data: string) =
  ## Preserve private diagnostic bytes as well as structured state. Never publish this file.
  if not dirExists(parentDir(path)): privateDir(parentDir(path))
  let temp = path & "." & newId("tmp")
  try:
    let fd = posix.open(temp.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, Mode(0o600))
    if fd < 0: raise newException(OmniError, "Cannot create durable state file: " & path)
    var offset = 0
    try:
      while offset < data.len:
        let written = posix.write(fd, unsafeAddr data[offset], data.len - offset)
        if written < 0:
          if errno == EINTR: continue
          raise newException(OmniError, "Cannot write durable state file: " & path)
        if written == 0: raise newException(OmniError, "Short write of durable state: " & path)
        offset += written
      if fsync(fd) != 0: raise newException(OmniError, "Cannot sync durable state file: " & path)
    finally: discard posix.close(fd)
    moveFile(temp, path)
    syncPath(parentDir(path), true)
  except:
    if fileExists(temp): removeFile(temp)
    raise

proc writeJson*(path: string, value: JsonNode) =
  writePrivateText(path, pretty(value) & "\n")

proc readJson*(path: string): JsonNode =
  try: result = parseFile(path)
  except CatchableError:
    raise newException(OmniError, "Cannot read JSON file: " & path)

proc installationRoot*(): string =
  let directory = getAppDir()
  if directory.lastPathPart == "bin": parentDir(directory) else: directory

proc liveExecutablePath*(): string =
  ## A different process (tmux or a test) must exec our running Linux image.
  ## Resolving this link to text would yield a stale " (deleted)" pathname
  ## after an atomic update. Only use it while this process is alive.
  "/proc/" & $getpid() & "/exe"

proc defaultWorkRoot*(): string = parentDir(installationRoot())

proc defaultConfig(): JsonNode =
  %*{"roots": [defaultWorkRoot()], "results_repository": "",
    "results_branch": "results", "scan_seconds": 15, "auto_publish": true,
    "max_parallelism": 64, "resource_limits": {},
    "secrets_file": "/home/work/.sec/.yek"}

proc invalidConfig(field, requirement: string) {.noreturn.} =
  # Field names are fixed by the schema. Never echo the rejected value or JSON.
  raise newException(OmniError,
    "Invalid configuration field '" & field & "': " & requirement)

proc validResourceName*(name: string): bool =
  name.len in 1..64 and name[0] in Letters and name.allCharsInSet(IdentChars + {'-'})

proc completeConfig(value: JsonNode): JsonNode =
  if value == nil or value.kind != JObject:
    raise newException(OmniError, "Configuration must be a JSON object")
  result = value.copy()
  for field, fallback in defaultConfig():
    if not result.hasKey(field): result[field] = fallback
  if result.hasKey("suffixes"):
    if result["suffixes"].kind != JArray or result["suffixes"].len == 0:
      invalidConfig("suffixes", "expected a non-empty list")
    for suffix in result["suffixes"]:
      if suffix.kind != JString or suffix.getStr.len == 0 or suffix.getStr in [".", ".."] or
          not suffix.getStr.allCharsInSet(IdentChars + {'.', '-'}):
        invalidConfig("suffixes", "invalid directory suffix")
  for key in ["installation", "card_branch", "card_results"]:
    if result.hasKey(key) and (result[key].kind != JString or result[key].getStr.len == 0 or
        '\0' in result[key].getStr):
      invalidConfig(key, "expected a non-empty string")
  if result["roots"].kind != JArray:
    invalidConfig("roots", "expected an array of directory paths (an empty array disables discovery)")
  for entry in result["roots"]:
    if entry.kind != JString or entry.getStr.strip.len == 0 or '\0' in entry.getStr:
      invalidConfig("roots", "each directory path must be a non-empty string without NUL characters")
  for field in ["results_repository", "results_branch", "secrets_file"]:
    if result[field].kind != JString or '\0' in result[field].getStr:
      invalidConfig(field, "expected a string without NUL characters")
  if result["results_branch"].getStr.strip.len == 0:
    invalidConfig("results_branch", "expected a non-empty branch name")
  if result["auto_publish"].kind != JBool:
    invalidConfig("auto_publish", "expected a boolean")
  if result["max_parallelism"].kind != JInt or
      result["max_parallelism"].getBiggestInt notin 1..64:
    invalidConfig("max_parallelism", "expected an integer between 1 and 64")
  # Legacy max_parallelism limited both workloads. Do not silently relax
  # that model limit on migration; new states default to ten model workers.
  if not result.hasKey("max_model_parallelism"):
    result["max_model_parallelism"] = %min(10,result["max_parallelism"].getInt)
  if result["max_model_parallelism"].kind != JInt or
      result["max_model_parallelism"].getBiggestInt notin 1..64:
    invalidConfig("max_model_parallelism", "expected an integer between 1 and 64")
  if result["resource_limits"].kind != JObject or result["resource_limits"].len > 128:
    invalidConfig("resource_limits", "expected an object with at most 128 resource limits")
  for name, limit in result["resource_limits"]:
    if not validResourceName(name) or limit.kind != JInt or limit.getBiggestInt notin 1..64:
      invalidConfig("resource_limits", "expected valid resource names and integer limits between 1 and 64")
  if result["scan_seconds"].kind != JInt:
    invalidConfig("scan_seconds", "expected a positive integer in seconds")
  let interval = result["scan_seconds"].getBiggestInt
  if interval <= 0 or interval > BiggestInt(high(int) div 1000):
    invalidConfig("scan_seconds", "expected a positive integer small enough for the millisecond timer")

proc readConfigFile(path: string): JsonNode =
  # Open once and reject special files before reading: a FIFO or directory at
  # config.json is an error, not an absent configuration or a blocking read.
  let descriptor = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK)
  if descriptor < 0:
    let code = errno
    if code == ENOENT and not symlinkExists(path): return nil
    raise newException(OmniError,
      "Cannot read config.json; check the file and permissions (OS error code " & $code & ")")
  defer: discard posix.close(descriptor)
  var information: Stat
  if fstat(descriptor, information) != 0 or not S_ISREG(information.st_mode):
    raise newException(OmniError, "Configuration path config.json must be a regular JSON file")
  var contents = ""
  var buffer: array[8192, char]
  while true:
    let count = posix.read(descriptor, addr buffer[0], buffer.len)
    if count < 0:
      if errno == EINTR: continue
      raise newException(OmniError, "Cannot read config.json; check the file and permissions")
    if count == 0: break
    let offset = contents.len
    contents.setLen(offset + count)
    copyMem(addr contents[offset], addr buffer[0], count)
  try:
    result = parseJson(contents)
  except CatchableError:
    raise newException(OmniError,
      "Invalid JSON in config.json; correct the file before continuing (the file was left unchanged)")

proc loadConfig*(root: string): JsonNode =
  ensureState(root)
  let saved = readConfigFile(root / "config.json")
  # Missing fields are migrated in memory only. Reading cannot silently rewrite
  # a legacy, invalid, or explicitly customized configuration.
  completeConfig(if saved == nil: newJObject() else: saved)

proc saveConfig*(root: string, config: JsonNode) =
  let validated = completeConfig(config)
  ensureState(root)
  let path = root / "config.json"
  var information: Stat
  if posix.stat(path.cstring, information) == 0:
    if not S_ISREG(information.st_mode):
      raise newException(OmniError, "Configuration path config.json must be a regular JSON file")
  elif errno != ENOENT or symlinkExists(path):
    raise newException(OmniError, "Cannot save config.json; check the file path and permissions")
  writeJson(path, validated)

proc acquireLock*(path: string): cint =
  privateDir(parentDir(path))
  result = posix.open(path.cstring, O_RDWR or O_CREAT or O_CLOEXEC, Mode(0o600))
  if result < 0:
    raise newException(OmniError,
      "Cannot acquire lock: lock file cannot be opened (OS error code " & $errno & ")")
  if cFlock(result, LockExclusive or LockNonblock) != 0:
    let code = errno
    discard posix.close(result)
    if code in [EWOULDBLOCK, EAGAIN]:
      raise newException(LockBusyError, "Already running or locked: " & path)
    raise newException(OmniError,
      "Cannot acquire lock: locking operation failed (OS error code " & $code & ")")

proc releaseLock*(fd: cint) =
  if fd >= 0:
    discard cFlock(fd, LockUnlock)
    discard posix.close(fd)

proc processIdentity*(pid: int): string =
  if pid <= 0: return ""
  try:
    let stat = readFile("/proc/" & $pid & "/stat")
    let closing = stat.rfind(')')
    if closing < 0: return ""
    let fields = stat[closing + 2 .. ^1].splitWhitespace
    if fields.len < 20 or fields[0] in ["Z", "X"]: return ""
    let boot = readFile("/proc/sys/kernel/random/boot_id").strip
    result = $pid & ":" & boot & ":" & fields[19]
  except CatchableError: result = ""

proc identityAlive*(identity: string): bool =
  if identity.len == 0: return false
  try:
    let pid = parseInt(identity.split(':')[0])
    result = processIdentity(pid) == identity
  except ValueError: result = false

proc safePath*(base, relative: string): string =
  if relative.len == 0 or relative.contains('\0') or relative.isAbsolute:
    raise newException(OmniError, "Expected a relative path inside the project")
  for part in relative.replace('\\', '/').split('/'):
    if part == "..": raise newException(OmniError, "Parent traversal is not permitted")
  let basePath = absolutePath(base).normalizedPath
  result = absolutePath(relative, basePath).normalizedPath
  if result != basePath and not result.startsWith(basePath & DirSep):
    raise newException(OmniError, "Path escapes the project")
  var cursor = basePath
  if symlinkExists(cursor): raise newException(OmniError, "Project root must not be a symlink")
  for part in relative.split(DirSep):
    if part.len == 0 or part == ".": continue
    cursor = cursor / part
    if symlinkExists(cursor): raise newException(OmniError, "Symlink path is not permitted: " & relative)

proc runCmd*(argv: seq[string], cwd = "", env: StringTableRef = nil,
             timeoutSec = 120): tuple[output: string, code: int] =
  if argv.len == 0 or argv[0].len == 0: raise newException(OmniError, "Empty command")
  var process: Process
  try:
    process = startProcess(argv[0], workingDir = cwd,
      args = (if argv.len > 1: argv[1..^1] else: @[]), env = env,
      options = {poUsePath, poStdErrToStdOut, poDaemon})
  except CatchableError:
    raise newException(OmniError, "Cannot start executable: " & argv[0])
  defer: process.close()
  process.inputStream.close()
  let fd = cint(process.outputHandle)
  let flags = fcntl(fd, F_GETFL)
  if flags >= 0: discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)
  let started = getMonoTime()
  var buffer: array[8192, char]
  var endOfStream = false
  var timedOut = false
  var finishedAt = 0'i64
  result.code = -1
  while true:
    while not endOfStream:
      let n = posix.read(fd, addr buffer[0], buffer.len)
      if n > 0:
        if result.output.len < 8 * 1024 * 1024:
          let keep = min(n, 8 * 1024 * 1024 - result.output.len)
          let oldLen = result.output.len
          result.output.setLen(oldLen + keep)
          copyMem(addr result.output[oldLen], addr buffer[0], keep)
      elif n == 0:
        endOfStream = true
      elif errno == EINTR: continue
      else: break
    let code = process.peekExitCode()
    let elapsed = (getMonoTime() - started).inMilliseconds
    if code != -1:
      result.code = code
      if endOfStream: break
      if finishedAt == 0: finishedAt = elapsed
      if elapsed - finishedAt > 1000:
        discard posix.kill(Pid(-process.processID), SIGKILL)
        break
    if timeoutSec > 0 and elapsed > int64(timeoutSec) * 1000:
      discard posix.kill(Pid(-process.processID), SIGKILL)
      discard process.waitForExit(2000)
      result.code = 124
      timedOut = true
      break
    sleep(10)
  if timedOut: result.output.add "\nCommand timed out.\n"

proc checkedCmd*(argv: seq[string], cwd = "", env: StringTableRef = nil,
                 timeoutSec = 120): string =
  let response = runCmd(argv, cwd, env, timeoutSec)
  if response.code != 0:
    # Do not echo argv or command output: either can contain credentials.
    raise newException(OmniError, "Command failed (" & $response.code & "): " & argv[0])
  response.output.strip
