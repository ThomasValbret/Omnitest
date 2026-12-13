## Project discovery and Git operations on the user's one existing checkout.
## The only deletion performed here is of explicitly declared, untracked outputs.
import std/[os, json, strutils, strtabs, algorithm, sets, tables, httpclient, uri, sha1]
import ./common, ./storage, ./manifest

proc gitEnvironment*(): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key notin ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
                  "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"]:
      result[key] = value
  result["GIT_TERMINAL_PROMPT"] = "0"
  result["GIT_PAGER"] = "cat"
  result["LC_ALL"] = "C"

proc git(args: seq[string], path: string, timeout = 120): tuple[output: string, code: int] =
  runCmd(@["git"] & args, path, gitEnvironment(), timeout)

proc gitRaw(args: seq[string], path: string, timeout = 120): string =
  let response = git(args, path, timeout)
  if response.code != 0:
    raise newException(OmniError, "Git operation failed (" & $response.code & ")")
  response.output

proc gitChecked(args: seq[string], path: string, timeout = 120): string =
  gitRaw(args, path, timeout).strip

proc validName(name: string): bool =
  if name.len == 0 or name.len > 128 or name in [".", ".."]: return false
  for c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}: return false
  true

proc validateRepositoryUrl*(remote: string) =
  if remote.len == 0 or remote[0] == '-' or remote.contains("::"):
    raise newException(OmniError, "A Git repository URL or local repository path is required")
  for c in remote:
    if ord(c) < 32 or ord(c) == 127:
      raise newException(OmniError, "Repository URL contains an invalid control character")
  if remote.contains("://"):
    let parsed = parseUri(remote)
    if parsed.scheme notin ["https", "http", "ssh", "git", "file"]:
      raise newException(OmniError, "Unsupported Git repository protocol")
    if parsed.query.len > 0 or parsed.anchor.len > 0:
      raise newException(OmniError, "Repository URLs must not contain query parameters or fragments")
    if parsed.password.len > 0 or
        (parsed.username.len > 0 and not (parsed.scheme == "ssh" and parsed.username == "git")):
      raise newException(OmniError, "Use SSH or a credential helper; repository URLs must not contain credentials")
  elif not remote.isAbsolute and remote.contains('@'):
    let user = remote.split('@')[0]
    if user != "git":
      raise newException(OmniError, "Use a Git SSH URL or credential helper without embedded credentials")

proc repositoryName(remote: string): string =
  var path = remote.strip(chars = {'/'})
  let slash = max(path.rfind('/'), path.rfind(':'))
  if slash >= 0: path = path[slash + 1 .. ^1]
  if path.endsWith(".git"): path.setLen(path.len - 4)
  if not validName(path): raise newException(OmniError, "Cannot derive a project name from repository")
  path

proc chooseManifest(project: JsonNode): string =
  let path = common.getStr(project, "path")
  result = common.getStr(project, "manifest", ".omnitest.json")
  if result == ".omnitest.json" and not fileExists(path / result) and
      fileExists(path / "omnitest.json"):
    result = "omnitest.json"
  discard safePath(path, result)

proc currentSha*(project: JsonNode): string =
  gitChecked(@["rev-parse", "--verify", "HEAD^{commit}"], common.getStr(project, "path"))

proc registerPath*(root: string, store: Store, path, name: string): JsonNode =
  ensureState(root)
  let requested = absolutePath(expandTilde(path)).normalizedPath
  if not dirExists(requested): raise newException(OmniError, "Project directory does not exist")
  if symlinkExists(requested): raise newException(OmniError, "Project directory must not be a symlink")
  let top = gitChecked(@["rev-parse", "--show-toplevel"], requested)
  if top.len == 0: raise newException(OmniError, "Project is not a Git checkout")
  let checkout = absolutePath(top).normalizedPath
  var alias = name
  if alias.len == 0:
    for known in listProjects(store):
      if common.getStr(known, "path") == checkout: return known
    let parentName = parentDir(checkout).lastPathPart
    let folderName = (if parentName.len > 4 and parentName.endsWith("work"):
      parentName else: checkout.lastPathPart)
    alias = (if folderName.endsWith("work") and folderName.len > 4:
      folderName[0 ..< folderName.len - 4] else: folderName).toLowerAscii
    for candidate in [".omnitest.json", "omnitest.json"]:
      if fileExists(checkout / candidate):
        try:
          let manifestName = common.getStr(loadManifest(safePath(checkout, candidate)), "name")
          if validName(manifestName): alias = manifestName
        except OmniError: discard
        break
  if not validName(alias): raise newException(OmniError, "Project name must contain only letters, digits, dot, dash or underscore")
  let previous = getProject(store, alias)
  if previous.kind != JNull and common.getStr(previous, "path") != checkout:
    raise newException(OmniError, "Project name is already assigned to another checkout")
  for known in listProjects(store):
    if common.getStr(known, "path") == checkout and common.getStr(known, "name") != alias:
      if name.len == 0: return known
      raise newException(OmniError, "Checkout is already registered under another project name")
  let origin = git(@["remote", "get-url", "origin"], checkout)
  if origin.code == 0: validateRepositoryUrl(origin.output.strip)
  let branch = git(@["symbolic-ref", "--quiet", "--short", "HEAD"], checkout)
  result = %*{"name": alias, "path": checkout,
    "remote": (if origin.code == 0: origin.output.strip else: ""),
    "branch": (if branch.code == 0: branch.output.strip else: ""),
    "profile": alias, "manifest": ".omnitest.json"}
  if previous.kind == JObject:
    for key in ["profile", "manifest"]:
      if previous.hasKey(key): result[key] = previous[key]
  result["manifest"] = %chooseManifest(result)
  putProject(store, result)

proc discoveryNote(path, message: string, quiet: bool) =
  if not quiet:
    # Keep stdout valid for `discover --json`, including for unusual filenames.
    stderr.writeLine("omnitest discover: " & $(%path) & ": " &
      message.replace('\n', ' ').replace('\r', ' '))

proc skipDiscoveryDirectory(path: string): bool =
  path.lastPathPart.toLowerAscii in [".git", ".hg", ".svn", ".sec", ".venv", "venv",
    "node_modules", "site-packages", "__pycache__", ".cache", ".pytest_cache",
    ".mypy_cache", ".ruff_cache", ".tox", ".nox", "nimcache", ".nimcache",
    "nimbledeps", ".nimble"] or fileExists(path / "pyvenv.cfg")

proc checkoutMarker(path: string): bool =
  dirExists(path / ".git") or fileExists(path / ".git") or
    symlinkExists(path / ".git")

proc discoveryDirectories(path: string, quiet: bool): seq[string] =
  try:
    for kind, child in walkDir(path, checkDir = true):
      # Symlinks are deliberately not followed, even if they point into work.
      if kind == pcDir and not skipDiscoveryDirectory(child): result.add child
  except OSError as error:
    discoveryNote(path, "Cannot scan directory: " & error.msg, quiet)
  result.sort()

proc collectCheckouts(path, statePath: string, quiet: bool,
    candidates: var seq[string]) =
  if path == statePath: return
  if checkoutMarker(path):
    candidates.add path
    # A submodule or vendored checkout belongs to its containing project.
    return
  # Avoid walking the object database of a bare Git repository. It has no
  # checkout that could safely be registered as a runnable project.
  if fileExists(path / "HEAD") and dirExists(path / "objects") and
      dirExists(path / "refs"):
    discoveryNote(path, "Bare Git repository has no working checkout", quiet)
    return
  for child in discoveryDirectories(path, quiet):
    collectCheckouts(child, statePath, quiet, candidates)

proc discoveryAlias(folder: string, trimWork = false): string =
  var source = folder.toLowerAscii
  if trimWork and source.len > 4 and source.endsWith("work"):
    source.setLen(source.len - 4)
  for c in source:
    if c in {'a'..'z', '0'..'9', '_', '.', '-'}:
      result.add c
    elif result.len == 0 or result[^1] != '-':
      result.add '-'
  result = result.strip(chars = {'-'})
  if result.len > 100: result.setLen(100)
  if not validName(result): result = "project"

proc aliasWithSuffix(alias, suffix: string): string =
  let length = min(alias.len, 127 - suffix.len)
  alias[0 ..< length] & "-" & suffix

proc discoverProjects*(root: string, store: Store, quiet = false): seq[JsonNode] =
  let config = loadConfig(root)
  if not config.hasKey("roots"): return
  let statePath = expandFilename(root).normalizedPath
  var knownPaths = initTable[string, JsonNode]()
  var usedNames = initHashSet[string]()
  var seen = initHashSet[string]()
  var discovered: seq[JsonNode] = @[]
  for known in listProjects(store):
    knownPaths[common.getStr(known, "path").normalizedPath] = known
    usedNames.incl common.getStr(known, "name").toLowerAscii

  proc alreadyDiscovered(path: string): bool =
    for checkout in seen:
      if path == checkout or path.startsWith(checkout & DirSep): return true

  proc registerGroup(workspace: string, candidates: seq[string]) =
    if candidates.len == 0:
      discoveryNote(workspace,
        "No Git checkout found; this directory will be scanned again", quiet)
      return
    for candidate in candidates:
      if alreadyDiscovered(candidate): continue
      seen.incl candidate
      if knownPaths.hasKey(candidate):
        discovered.add knownPaths[candidate]
        continue
      # A direct checkout keeps its directory's name. A wrapper, at any
      # depth, gives its alias to the only checkout below it.
      let groupAlias = discoveryAlias(workspace.lastPathPart,
        trimWork = candidate != workspace)
      let repoAlias = discoveryAlias(candidate.lastPathPart)
      var preferred = (if candidates.len == 1: groupAlias else:
        aliasWithSuffix(groupAlias, repoAlias))
      # Keep the existing manifest-name convention, including its profile
      # association, when a valid manifest is already present. An absent or
      # malformed manifest still leaves the directory-based alias available.
      for filename in [".omnitest.json", "omnitest.json"]:
        if fileExists(candidate / filename):
          try:
            let manifestName = common.getStr(
              loadManifest(safePath(candidate, filename)), "name")
            if validName(manifestName): preferred = manifestName
          except CatchableError: discard
          break
      var alias = preferred
      if alias.toLowerAscii in usedNames:
        alias = aliasWithSuffix(groupAlias, repoAlias)
      if alias.toLowerAscii in usedNames:
        alias = aliasWithSuffix(preferred, digest(candidate)[0 .. 9])
      var collision = 0
      while alias.toLowerAscii in usedNames:
        inc collision
        alias = aliasWithSuffix(preferred,
          digest(candidate & ":" & $collision)[0 .. 9])
      try:
        # Discovery does not require a valid manifest. `plan`, `init` and
        # `run` perform their own checks when the user requests them.
        let project = registerPath(root, store, candidate, alias)
        knownPaths[common.getStr(project, "path")] = project
        usedNames.incl common.getStr(project, "name").toLowerAscii
        discovered.add project
        if alias != preferred:
          discoveryNote(candidate, "Alias " & $(%preferred) &
            " is already in use; registered as " & $(%alias), quiet)
      except CatchableError as error:
        discoveryNote(candidate, "Could not register checkout: " & error.msg, quiet)

  var bases: seq[string] = @[]
  for configured in strings(config["roots"]):
    let requested = absolutePath(expandTilde(configured)).normalizedPath
    if not dirExists(requested) or symlinkExists(requested):
      discoveryNote(requested,
        "Root is missing or is a symlink; no directories were scanned", quiet)
      continue
    try:
      let base = expandFilename(requested).normalizedPath
      if base notin bases: bases.add base
    except OSError as error:
      discoveryNote(requested, "Cannot resolve root: " & error.msg, quiet)
  # An enclosing configured root must run before any overlapping inner root.
  bases.sort()
  for base in bases:
    if base == statePath or alreadyDiscovered(base): continue
    if checkoutMarker(base):
      registerGroup(base, @[base])
    else:
      for workspace in discoveryDirectories(base, quiet):
        if workspace == statePath or alreadyDiscovered(workspace): continue
        var candidates: seq[string] = @[]
        collectCheckouts(workspace, statePath, quiet, candidates)
        registerGroup(workspace, candidates)
  result = discovered

proc addProject*(root: string, store: Store, url, name: string): JsonNode =
  validateRepositoryUrl(url)
  let repoName = repositoryName(url)
  let alias = (if name.len > 0: name else: repoName.toLowerAscii)
  if not validName(alias): raise newException(OmniError, "Invalid project name")
  let existing = getProject(store, alias)
  if existing.kind != JNull:
    if common.getStr(existing, "remote") != url:
      raise newException(OmniError, "Project name already refers to another repository")
    return existing
  let config = loadConfig(root)
  let roots = (if config.hasKey("roots"): strings(config["roots"]) else: @[])
  let base = absolutePath(expandTilde(if roots.len > 0: roots[0] else: getHomeDir() / "work"))
  createDir(base)
  let workspace = safePath(base, alias & "work")
  createDir(workspace)
  let checkout = safePath(workspace, repoName)
  if dirExists(checkout) or fileExists(checkout):
    let origin = git(@["remote", "get-url", "origin"], checkout)
    if origin.code != 0 or origin.output.strip != url:
      raise newException(OmniError, "Destination already exists and is not the requested repository")
    discard gitChecked(@["rev-parse", "--verify", "HEAD^{commit}"], checkout)
  else:
    let cloned = git(@["clone", "--single-branch", "--", url, checkout], workspace, 600)
    if cloned.code != 0:
      raise newException(OmniError, "Clone failed; no existing project files were removed")
  registerPath(root, store, checkout, alias)

proc githubParts(remote: string): tuple[owner, repo: string] =
  var path = ""
  if remote.startsWith("git@github.com:"):
    path = remote["git@github.com:".len .. ^1]
  elif remote.startsWith("https://github.com/"):
    path = remote["https://github.com/".len .. ^1]
  elif remote.startsWith("ssh://git@github.com/"):
    path = remote["ssh://git@github.com/".len .. ^1]
  else: return
  path = path.strip(chars = {'/'})
  let parts = path.split('/')
  if parts.len != 2 or not validName(parts[0]): return
  var repo = parts[1]
  if repo.endsWith(".git"): repo.setLen(repo.len - 4)
  if not validName(repo): return
  (parts[0], repo)

proc remoteManifest(remote, sha, filename: string): string =
  ## Best effort optimization only. The authoritative file is verified after
  ## checkout. Tokens stay in HTTP headers and never enter argv or persisted data.
  let parts = githubParts(remote)
  if parts.owner.len == 0: return ""
  var client = newHttpClient(timeout = 12000)
  defer: client.close()
  client.headers = newHttpHeaders({"User-Agent": "Omnitest/0.1", "Accept": "application/vnd.github.raw+json"})
  let token = getEnv("GITHUB_TOKEN", getEnv("GH_TOKEN"))
  if token.len > 0: client.headers["Authorization"] = "Bearer " & token
  try:
    let endpoint = "https://api.github.com/repos/" & parts.owner & "/" & parts.repo &
      "/contents/" & encodeUrl(filename, usePlus = false) & "?ref=" & sha
    let response = client.get(endpoint)
    if response.code == Http200:
      let body = response.body
      if body.len <= 1024 * 1024: result = body
  except CatchableError:
    result = ""

proc syncProject*(root: string, project: JsonNode, lockHeld = false): tuple[sha: string, manifest: JsonNode] =
  ensureState(root)
  let path = common.getStr(project, "path")
  let name = common.getStr(project, "name")
  var projectLock = -1.cint
  if not lockHeld: projectLock = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
  defer: releaseLock(projectLock)
  let workerLock = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
  defer: releaseLock(workerLock)
  let remote = common.getStr(project, "remote")
  validateRepositoryUrl(remote)
  let branch = common.getStr(project, "branch")
  if branch.len == 0: raise newException(OmniError, "Synchronization requires the project's existing branch")
  discard gitChecked(@["check-ref-format", "refs/heads/" & branch], path)
  if gitChecked(@["symbolic-ref", "--quiet", "--short", "HEAD"], path) != branch:
    raise newException(OmniError, "Checkout branch changed; register its intended branch explicitly")
  if gitChecked(@["status", "--porcelain=v1", "--untracked-files=no"], path).len > 0:
    raise newException(OmniError, "Tracked or staged local changes prevent synchronization")
  let remoteRef = "refs/heads/" & branch
  let advertised = git(@["ls-remote", "--exit-code", "--heads", remote, remoteRef], path)
  if advertised.code != 0:
    raise newException(OmniError, "Cannot resolve the remote revision; synchronization is offline or unavailable")
  let fields = advertised.output.splitWhitespace
  if fields.len != 2 or fields[1] != remoteRef:
    raise newException(OmniError, "Remote branch is unavailable or ambiguous")
  let expected = fields[0]
  var filename = chooseManifest(project)
  let downloaded = remoteManifest(remote, expected, filename)
  if currentSha(project) != expected:
    # Fetch the advertised object, not a moving branch. A remote that disallows
    # this leaves the campaign unstarted instead of silently choosing a newer SHA.
    discard gitChecked(@["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", remote, expected], path, 600)
    if git(@["merge-base", "--is-ancestor", "HEAD", expected], path).code != 0:
      raise newException(OmniError, "Local branch is ahead or diverged; automatic synchronization is ff-only")
    discard gitChecked(@["-c", "core.hooksPath=/dev/null", "merge", "--ff-only", "--no-edit", expected], path)
  if currentSha(project) != expected:
    raise newException(OmniError, "Checkout no longer matches the selected source revision")
  filename = chooseManifest(project)
  let manifestPath = safePath(path, filename)
  if not fileExists(manifestPath): raise newException(OmniError, "Project is missing .omnitest.json")
  let committed = git(@["cat-file", "blob", expected & ":" & filename], path)
  if committed.code != 0 or committed.output != readFile(manifestPath):
    raise newException(OmniError, "Online campaigns require the manifest committed at the selected source revision")
  if downloaded.len > 0 and downloaded != readFile(manifestPath):
    raise newException(OmniError, "Downloaded manifest differs from the selected checkout")
  result.sha = expected
  result.manifest = loadManifest(manifestPath)
  if result.manifest.hasKey("source"):
    let declaredBranch = common.getStr(result.manifest["source"], "branch")
    if declaredBranch.len > 0 and declaredBranch != branch:
      raise newException(OmniError, "Manifest source branch differs from the project's registered branch")

proc relativeList(manifest: JsonNode, section, key: string): seq[string] =
  if manifest.kind == JObject and manifest.hasKey(section) and
      manifest[section].kind == JObject and manifest[section].hasKey(key):
    for path in strings(manifest[section][key]):
      if path.isAbsolute or path.contains('\\'):
        raise newException(OmniError, "Generated paths must be relative to the project")
      for component in path.split('/'):
        if component in ["..", ".git"]:
          raise newException(OmniError, "Generated paths cannot traverse parents or Git metadata")
      result.add path.normalizedPath

proc under(path, directory: string): bool =
  path == directory or path.startsWith(directory & "/")

proc nestedCheckoutSnapshot(path: string, visited: var HashSet[string]): string =
  ## A submodule's porcelain status does not change when an already modified
  ## or untracked file changes again. Fingerprint actual inputs, as for the
  ## superproject, without requiring an Omnitest manifest in the submodule.
  let base = absolutePath(path).normalizedPath.normalizePathEnd
  if base in visited:
    raise newException(OmniError, "Nested checkout cycle prevents source fingerprinting")
  visited.incl base
  defer: visited.excl base
  let top = git(@["rev-parse", "--show-toplevel"], base)
  if top.code != 0 or absolutePath(top.output.strip).normalizedPath.normalizePathEnd != base:
    # Git otherwise walks up to the superproject from an uninitialized gitlink.
    # Its normal empty directory is stable; unexpected contents need explicit
    # initialization instead of being silently omitted from the source input.
    for _, _ in walkDir(base):
      raise newException(OmniError, "Uninitialized nested checkout contains files")
    return digest("uninitialized")
  var files: seq[string]
  var seen = initHashSet[string]()
  for relative in gitRaw(@["ls-files", "--cached", "--others", "--exclude-standard", "-z"], base).split('\0'):
    if relative.len > 0 and relative notin seen:
      seen.incl relative
      files.add relative
  files.sort()
  var material = "HEAD:" & gitChecked(@["rev-parse", "--verify", "HEAD^{commit}"], base) & "\n"
  for relative in files:
    let full = base / relative
    material.add $relative.len & ":" & relative & ":"
    if symlinkExists(full):
      material.add "symlink:" & digest(expandSymlink(full))
    elif fileExists(full):
      material.add "file:" & ($secureHashFile(full)).toLowerAscii & ":" & $getFilePermissions(full)
    elif dirExists(full):
      material.add "directory:" & nestedCheckoutSnapshot(full, visited)
    else:
      material.add "missing"
    material.add '\n'
  digest(material)

proc projectSnapshot*(project: JsonNode): string =
  let path = common.getStr(project, "path")
  let filename = chooseManifest(project)
  let spec = loadManifest(safePath(path, filename))
  var exclusions = relativeList(spec, "cleanup", "paths") & relativeList(spec, "workspace", "ignore_paths")
  for excluded in exclusions:
    if excluded.len == 0 or excluded == "." or under(excluded, ".git"):
      raise newException(OmniError, "Output exclusions must name specific generated paths")
    discard safePath(path, excluded)
  let trackedRaw = gitRaw(@["ls-files", "--cached", "-z"], path)
  var tracked = initHashSet[string]()
  var files: seq[string] = @[]
  for item in trackedRaw.split('\0'):
    if item.len > 0 and item notin tracked:
      tracked.incl item
      files.add item
  let otherRaw = gitRaw(@["ls-files", "--others", "--exclude-standard", "-z"], path)
  for item in otherRaw.split('\0'):
    if item.len == 0 or item in tracked: continue
    var excluded = false
    for generated in exclusions:
      if under(item, generated): excluded = true
    if not excluded or item == filename: files.add item
  if filename notin tracked and filename notin files:
    # Offline first-use can have a local manifest not yet committed, including
    # an ignored one. Its instructions still belong to the frozen input.
    files.add filename
  files.sort()
  var visited = initHashSet[string]()
  visited.incl absolutePath(path).normalizedPath
  var material = "HEAD:" & currentSha(project) & "\n"
  for relative in files:
    let full = path / relative
    material.add $relative.len & ":" & relative & ":"
    if symlinkExists(full):
      material.add "symlink:" & digest(expandSymlink(full))
    elif fileExists(full):
      material.add "file:" & ($secureHashFile(full)).toLowerAscii & ":" & $getFilePermissions(full)
    elif dirExists(full):
      material.add "directory:" & nestedCheckoutSnapshot(full, visited)
    else: material.add "missing"
    material.add '\n'
  digest(material)

proc cleanProject*(project: JsonNode, manifest: JsonNode) =
  let path = common.getStr(project, "path")
  let trackedRaw = gitRaw(@["ls-files", "--cached", "-z"], path)
  let tracked = trackedRaw.split('\0')
  var paths: seq[string] = @[]
  for relative in relativeList(manifest, "cleanup", "paths"):
    if relative.len == 0 or relative == "." or under(relative, ".git"):
      raise newException(OmniError, "Cleanup must name specific untracked generated paths")
    let full = safePath(path, relative)
    for spec in [".omnitest.json", "omnitest.json"]:
      if under(spec, relative):
        raise newException(OmniError, "Cleanup cannot remove the project's manifest")
    for source in tracked:
      # A tracked ancestor can be a gitlink. Its descendants belong to the
      # submodule's own index, so the superproject must not delete them either.
      if source.len > 0 and (under(source, relative) or under(relative, source)):
        raise newException(OmniError, "Cleanup refuses to remove tracked files")
    paths.add full
  # Validate the complete allowlist before the first deletion.
  for full in paths:
    if dirExists(full): removeDir(full)
    elif fileExists(full): removeFile(full)
