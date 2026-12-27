## A private tmux server. Pane creation is a launch acknowledgement, not a result.
import std/[os, json, strutils, strtabs]
import posix
import ../[common, campaign_protocol]

proc tmuxSocket*(root: string): string = root / "tmux.sock"
proc tmuxSessionName*(runId: string): string = "omni-" & digest(runId)[0 .. 23]

proc tmuxExecutable*(): string =
  result = findExe("tmux")
  if result.len == 0:
    raise newException(OmniError, "tmux is required for native campaigns; install tmux 3.2 or newer")

proc tmuxVersion*(): string =
  let response = runCmd(@[tmuxExecutable(), "-V"], env = nativeProtocolEnvironment(), timeoutSec = 10)
  if response.code != 0:
    raise newException(OmniError, "tmux is unavailable; check its installation")
  result = response.output.strip
  let parts = result.splitWhitespace
  var major, minor = -1
  if parts.len == 2:
    let version = parts[1].split('.')
    if version.len >= 2:
      try:
        major = parseInt(version[0])
        var digits = ""
        for character in version[1]:
          if character notin {'0'..'9'}: break
          digits.add(character)
        minor = parseInt(digits)
      except ValueError: discard
  if major < 3 or (major == 3 and minor < 2):
    raise newException(OmniError, "Native campaigns require tmux 3.2 or newer")

proc command(root: string, arguments: seq[string]): tuple[output: string, code: int] =
  let socket = tmuxSocket(root)
  if socket.len >= 100:
    raise newException(OmniError, "State directory path is too long for the private tmux socket")
  runCmd(@[tmuxExecutable(), "-S", socket, "-f", "/dev/null"] & arguments,
    env = nativeProtocolEnvironment(), timeoutSec = 15)

const PaneFormat = "#{session_name}\t#{session_id}\t#{window_id}\t#{pane_id}\t#{pane_pid}\t#{pane_dead}\t#{pid}"

proc paneRecord(root, runId, line: string): JsonNode =
  let fields = line.strip.split('\t')
  if fields.len != 7 or fields[0] != tmuxSessionName(runId):
    raise newException(OmniError, "tmux returned an invalid campaign identity")
  var panePid, serverPid: int
  try:
    panePid = parseInt(fields[4])
    serverPid = parseInt(fields[6])
  except ValueError:
    raise newException(OmniError, "tmux returned an invalid process identity")
  %*{"socket": tmuxSocket(root), "session_name": fields[0], "session_id": fields[1],
     "window_id": fields[2], "pane_id": fields[3], "pane_pid": panePid,
     "pane_dead": fields[5] == "1", "pane_identity": processIdentity(panePid),
     "server_pid": serverPid, "server_identity": processIdentity(serverPid)}

proc inspectTmux*(root, runId: string): JsonNode =
  var info: Stat
  if lstat(tmuxSocket(root).cstring, info) != 0:
    if errno == ENOENT: return newJNull()
    raise newException(OmniError, "Cannot inspect the private tmux socket")
  if not S_ISSOCK(info.st_mode):
    raise newException(OmniError, "A non-socket entry occupies the private tmux socket path")
  let observed = command(root, @["list-panes", "-a", "-F", PaneFormat])
  if observed.code != 0: return newJNull() # A server lost with the host may leave its socket.
  for line in observed.output.splitLines:
    if line.split('\t')[0] == tmuxSessionName(runId):
      if result != nil and result.kind != JNull:
        raise newException(OmniError, "Campaign tmux session has unexpected extra panes")
      result = paneRecord(root, runId, line)
  if result == nil: result = newJNull()

proc sameTmux*(expected, observed: JsonNode): bool =
  if expected.isNil or observed.isNil or expected.kind != JObject or observed.kind != JObject:
    return false
  for key in ["socket", "session_name", "session_id", "window_id", "pane_id", "server_identity"]:
    if common.getStr(expected, key).len == 0 or common.getStr(expected, key) != common.getStr(observed, key):
      return false
  if getInt(expected, "pane_pid") != getInt(observed, "pane_pid"): return false
  if not getBool(observed, "pane_dead"):
    return common.getStr(expected, "pane_identity").len > 0 and
      common.getStr(expected, "pane_identity") == common.getStr(observed, "pane_identity")
  true

proc createTmux*(root, runId: string, generation: int, executable, cwd: string): JsonNode =
  discard tmuxVersion()
  if inspectTmux(root, runId).kind != JNull:
    raise newException(OmniError, "Campaign tmux session already exists; reconcile its ownership first")
  # More than one shell-command argument makes tmux exec directly, without sh -c.
  # Only controlled arguments enter this command; provider secrets stay outside tmux.
  var arguments = @["new-session", "-d", "-E", "-P", "-F", PaneFormat,
    "-s", tmuxSessionName(runId), "-n", "campaign", "-c", cwd,
    "-e", "OMNITEST_HOME=" & root]
  for key, value in nativeProtocolEnvironment():
    if value.contains('\0') or value.contains(';'):
      raise newException(OmniError, "Control environment contains an unsupported tmux delimiter")
    arguments.add(@["-e", key & "=" & value])
  for value in [root, executable, cwd]:
    if value.contains(';') or value.contains('\0'):
      raise newException(OmniError, "Campaign path contains an unsupported tmux delimiter")
  arguments.add(@[executable, "__native-run", runId, $generation])
  let launched = command(root, arguments)
  if launched.code != 0:
    raise newException(OmniError, "Cannot create the native tmux session; reconcile before retrying")
  result = paneRecord(root, runId, launched.output)
  let target = common.getStr(result, "window_id")
  for option in [["remain-on-exit", "on"], ["allow-rename", "off"], ["automatic-rename", "off"]]:
    if command(root, @["set-option", "-w", "-t", target, option[0], option[1]]).code != 0:
      raise newException(OmniError, "Cannot configure the native tmux session")

proc removeOwnedTmux*(root, runId: string, expected: JsonNode) =
  let actual = inspectTmux(root, runId)
  if actual.kind == JNull: return
  if not sameTmux(expected, actual) or not getBool(actual, "pane_dead"):
    raise newException(OmniError, "Refusing to remove an unverified or live tmux session")
  if command(root, @["kill-session", "-t", common.getStr(actual, "session_id")]).code != 0:
    raise newException(OmniError, "Cannot remove the completed native tmux session")

proc attachTmux*(root, runId: string, expected: JsonNode): int =
  let actual = inspectTmux(root, runId)
  if actual.kind == JNull:
    raise newException(OmniError, "This campaign has no tmux session; consult status or resume")
  if not sameTmux(expected, actual):
    raise newException(OmniError, "tmux session ownership differs from the campaign; attach refused")
  let argv = @[tmuxExecutable(), "-S", tmuxSocket(root), "-f", "/dev/null",
    "attach-session", "-E", "-t", common.getStr(actual, "session_id")]
  let cargs = allocCStringArray(argv)
  defer: deallocCStringArray(cargs)
  discard posix.execv(argv[0].cstring, cargs)
  raise newException(OmniError, "Cannot attach to the native tmux session")

proc startCardWorker*(root, session, spec: string): int =
  ## The controller retains Git authentication outside tmux. Only the worker
  ## reads card secrets, after it has claimed the existing launch permit.
  # The controller waits for handoff. /proc/self/exe here would name tmux.
  let executable = liveExecutablePath()
  var args = @["new-session", "-d", "-E", "-P", "-F", "#{pane_pid}",
    "-s", session, "-c", root, "-e", "OMNITEST_HOME=" & root]
  for key, value in nativeProtocolEnvironment():
    args.add(@["-e", key & "=" & value])
  # Never place proxy credentials in tmux arguments.
  for key in PackageNetwork:
    let value = getEnv(key)
    if value.len > 0 and '@' notin value and '?' notin value and ';' notin value:
      args.add(@["-e", key & "=" & value])
  args.add(@[executable, "__worker", spec])
  for arg in args:
    if ';' in arg or '\0' in arg: raise newException(OmniError, "Délimiteur tmux interdit.")
  # A previous worker may have sealed its result just before its pane exits.
  for attempt in 0..10:
    let launched = command(root, args)
    if launched.code == 0:
      try: return parseInt(launched.output.strip)
      except ValueError: break
    if "duplicate session" notin launched.output: break
    sleep(50)
  raise newException(OmniError, "Impossible de démarrer la session tmux de la fiche.")
