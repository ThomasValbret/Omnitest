## Opt-in, run-scoped public proof staging. The producer owns sanitization;
## Omnitest never crawls the checkout, private ledgers or raw process logs.
import std/[algorithm, json, os, strtabs, strutils]
import posix
import ./common

const
  MaxProofFiles = 1000
  MaxProofEntries = 4000
  MaxProofFileBytes = 32 * 1024 * 1024
  MaxProofBytes = 128 * 1024 * 1024
  MaxProofComponents = 16
  PrivateDir = {fpUserRead, fpUserWrite, fpUserExec}

var OpenNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
var OpenDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
proc openAt(fd: cint, name: cstring, flags: cint): cint
  {.importc: "openat", header: "<fcntl.h>".}

type ProofRefusal = object of CatchableError

proc refuse(reason: string) {.noreturn.} =
  raise newException(ProofRefusal, reason)

proc proofDepth*(project: JsonNode): int =
  getInt(project, "proof_depth", 1)

proc runProofDepth*(run: JsonNode): int =
  if run.hasKey("project_record"): proofDepth(run["project_record"])
  else: 1

proc validComponent(name: string): bool =
  name.len in 1..128 and name[0] != '.' and
    name.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-'})

proc setProofEnvironment*(env: StringTableRef, project: JsonNode, runDirectory, scope: string) =
  # Never inherit these controls from the shell, a card or an env profile.
  env.del("OMNITEST_PROOF_DIR")
  env.del("OMNITEST_PROOF_DEPTH")
  let depth = proofDepth(project)
  if depth == 1: return
  if depth notin 2..3 or not validComponent(scope):
    raise newException(OmniError, "Invalid local proof depth or scope")
  let base = safePath(runDirectory, "proof-input")
  let directory = safePath(base, scope)
  for path in [base, directory, safePath(directory, "2")]:
    createDir(path)
    setFilePermissions(path, PrivateDir)
  if depth == 3:
    let path = safePath(directory, "3")
    createDir(path)
    setFilePermissions(path, PrivateDir)
  env["OMNITEST_PROOF_DIR"] = directory
  env["OMNITEST_PROOF_DEPTH"] = $depth

proc containsSecret(value: string, secrets: seq[string]): bool =
  for secret in secrets:
    if secret.len > 0 and value.contains(secret): return true

proc safeNames(fd: cint): seq[string] =
  ## Linux procfs refers to the open directory, not a mutable producer path.
  for _, name in walkDir("/proc/self/fd/" & $fd, relative = true, checkDir = true):
    if not validComponent(name): refuse("unsafe_path")
    if result.len >= MaxProofEntries: refuse("entry_limit")
    result.add name
  result.sort()

proc descriptor(fd: cint, name: string): cint =
  result = openAt(fd, name.cstring, O_RDONLY or O_CLOEXEC or OpenNoFollow or O_NONBLOCK)
  if result < 0: refuse("unsafe_or_unreadable_entry")

proc directoryDescriptor(fd: cint, name: string): cint =
  result = openAt(fd, name.cstring, O_RDONLY or O_CLOEXEC or OpenNoFollow or OpenDirectory)
  if result < 0: refuse("unsafe_or_unreadable_directory")

proc snapshotFile(fd: cint, size: int): string =
  result = newString(size)
  var offset = 0
  while offset < size:
    let n = posix.read(fd, addr result[offset], size - offset)
    if n < 0 and errno == EINTR: continue
    if n <= 0: refuse("artifact_changed_or_unreadable")
    offset += n
  var extra: char
  var n: int
  while true:
    n = posix.read(fd, addr extra, 1)
    if n < 0 and errno == EINTR: continue
    break
  if n != 0: refuse("artifact_changed_or_unreadable")

proc sha256(path: string): string =
  let response = runCmd(@["sha256sum", "--", path], timeoutSec = 30)
  let fields = response.output.splitWhitespace
  if response.code != 0 or fields.len == 0 or fields[0].len != 64 or
      not fields[0].allCharsInSet({'0'..'9', 'a'..'f'}):
    refuse("checksum_unavailable")
  fields[0]

proc syncProofPath(path: string, directory = false) =
  let flags = O_RDONLY or O_CLOEXEC or OpenNoFollow or
    (if directory: OpenDirectory else: 0.cint)
  let fd = posix.open(path.cstring, flags)
  if fd < 0: refuse("snapshot_sync_failed")
  defer: discard posix.close(fd)
  if fsync(fd) != 0: refuse("snapshot_sync_failed")

type Snapshot = object
  entries, bytes: int
  files: JsonNode
  target: string
  secrets: seq[string]

proc collect(snapshot: var Snapshot, directory: cint, relative: string, components: int) =
  if components > MaxProofComponents: refuse("path_depth_limit")
  for name in safeNames(directory):
    inc snapshot.entries
    if snapshot.entries > MaxProofEntries: refuse("entry_limit")
    let path = relative & "/" & name
    if containsSecret(path, snapshot.secrets): refuse("known_secret")
    let fd = descriptor(directory, name)
    try:
      var info: Stat
      if fstat(fd, info) != 0: refuse("unsafe_or_unreadable_entry")
      if S_ISDIR(info.st_mode):
        collect(snapshot, fd, path, components + 1)
      elif S_ISREG(info.st_mode):
        if info.st_nlink != 1: refuse("unsafe_hardlink")
        if snapshot.files.len >= MaxProofFiles: refuse("file_limit")
        if info.st_size < 0 or info.st_size > MaxProofFileBytes or
            info.st_size > MaxProofBytes - snapshot.bytes:
          refuse("size_limit")
        let content = snapshotFile(fd, int(info.st_size))
        if containsSecret(content, snapshot.secrets): refuse("known_secret")
        let target = snapshot.target / path
        createDir(parentDir(target))
        writeFile(target, content)
        setFilePermissions(target, {fpUserRead, fpUserWrite})
        syncProofPath(target)
        var parent = parentDir(target)
        while parent != snapshot.target:
          syncProofPath(parent, directory = true)
          parent = parentDir(parent)
        snapshot.bytes += content.len
        snapshot.files.add %*{"path": path, "bytes": content.len, "sha256": sha256(target)}
      else:
        refuse("unsafe_file_type")
    finally:
      discard posix.close(fd)

proc snapshotProof*(runDirectory, reports: string, run: JsonNode, secrets: seq[string]) =
  ## Terminal runs seal a single immutable report snapshot. Unsafe evidence
  ## fails closed: publish only a controlled refusal manifest, never partial data.
  let depth = runProofDepth(run)
  if depth notin 2..3: return
  var scopes: seq[string]
  if run.hasKey("native"): scopes.add "native"
  else:
    for unit in run["units"]:
      for attempt in unit["attempts"]:
        scopes.add common.getStr(attempt, "id")
  let destination = reports / "evidence"
  if symlinkExists(destination):
    raise newException(OmniError, "Unsafe unsealed proof snapshot")
  # Recovery before sealed.json: regenerate a terminal snapshot, never
  # mutate a report that was already sealed or published.
  if dirExists(destination): removeDir(destination)
  let temporary = reports / newId("proof")
  createDir(temporary)
  setFilePermissions(temporary, PrivateDir)
  var snapshot = Snapshot(files: newJArray(), target: temporary, secrets: secrets)
  var manifest = %*{"schema_version": 1, "depth": depth,
    "status": "not_provided", "files": [], "total_bytes": 0}
  let source = runDirectory / "proof-input"
  try:
    try:
      var info: Stat
      if posix.lstat(source.cstring, info) != 0:
        if errno != ENOENT: refuse("unsafe_or_unreadable_directory")
      else:
        let input = posix.open(source.cstring, O_RDONLY or O_CLOEXEC or OpenNoFollow or OpenDirectory)
        if input < 0: refuse("unsafe_or_unreadable_directory")
        try:
          for scope in safeNames(input):
            inc snapshot.entries
            if scope notin scopes: refuse("undeclared_scope")
            if containsSecret(scope, secrets): refuse("known_secret")
            let scopeFd = directoryDescriptor(input, scope)
            try:
              for level in safeNames(scopeFd):
                inc snapshot.entries
                if snapshot.entries > MaxProofEntries: refuse("entry_limit")
                if level notin ["2", "3"]: refuse("undeclared_scope")
                if level == "3" and depth == 2: continue
                let levelFd = directoryDescriptor(scopeFd, level)
                try:
                  collect(snapshot, levelFd, scope & "/" & level, 2)
                finally:
                  discard posix.close(levelFd)
            finally:
              discard posix.close(scopeFd)
        finally:
          discard posix.close(input)
      manifest["status"] = %(if snapshot.files.len == 0: "not_provided" else: "collected")
      manifest["files"] = snapshot.files
      manifest["total_bytes"] = %snapshot.bytes
      manifest["levels"] = newJObject()
      for level in 2..depth:
        var count = 0
        for entry in snapshot.files:
          if common.getStr(entry, "path").split('/')[1] == $level: inc count
        manifest["levels"][$level] = %*{"files": count,
          "status": (if count == 0: "not_provided" else: "collected")}
    except CatchableError as error:
      removeDir(temporary)
      createDir(temporary)
      setFilePermissions(temporary, PrivateDir)
      manifest["status"] = %"refused"
      manifest["reason_code"] = %(if error of ProofRefusal: error.msg else: "collection_error")
    writeJson(temporary / "manifest.json", manifest)
    moveDir(temporary, destination)
    # The evidence and its directory entries must be durable before the
    # publisher writes sealed.json.
    syncProofPath(reports, directory = true)
  finally:
    if dirExists(temporary): removeDir(temporary)

proc evidenceFiles*(reports: string, depth: int): seq[string] =
  if depth notin 2..3: return
  let evidence = safePath(reports, "evidence/manifest.json")
  let manifest = readJson(evidence)
  if getInt(manifest, "schema_version") != 1 or getInt(manifest, "depth") != depth or
      not manifest.hasKey("files") or manifest["files"].kind != JArray or
      manifest["files"].len > MaxProofFiles:
    raise newException(OmniError, "Invalid proof manifest")
  result = @["evidence/manifest.json"]
  for entry in manifest["files"]:
    let path = common.getStr(entry, "path")
    let parts = path.split('/')
    if parts.len notin 3..MaxProofComponents + 1 or parts[1] notin ["2", "3"] or
        (depth == 2 and parts[1] == "3"):
      raise newException(OmniError, "Invalid proof file path")
    for part in parts:
      if not validComponent(part): raise newException(OmniError, "Invalid proof file path")
    let name = "evidence/" & path
    if name in result: raise newException(OmniError, "Duplicate proof file")
    discard safePath(reports, name)
    result.add name
