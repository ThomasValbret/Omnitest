## Project discovery and Git operations on the user's one existing checkout.
## The only deletion performed here is of explicitly declared, untracked outputs.
import std/[os, json, strutils, strtabs, algorithm, sets, tables, httpclient, uri, sha1]
import posix
import ./common, ./storage, ./manifest, ./github

proc availability(status, reason, hint: string, runnable = false,
    syncable = false): JsonNode =
  %*{"status": status, "reason": reason, "hint": hint,
    "runnable": runnable, "syncable": syncable, "head_sha": "", "branch": ""}

proc gitIssue(output: string, code: int, linked = false): JsonNode =
  ## Classify known errors, never return Git's output: paths/configuration can
  ## contain credentials, and Git sometimes prints a malformed gitfile verbatim.
  let message = output.toLowerAscii
  if code == 124:
    return availability("inaccessible", "Git inspection timed out",
      "Check filesystem availability and retry the project diagnostic.")
  if "dubious ownership" in message or "unsafe repository" in message:
    return availability("untrusted", "Git refused an untrusted repository owner",
      "Examine repository ownership; if trusted, approve this exact path in Git safe.directory explicitly.")
  if "permission denied" in message or "operation not permitted" in message:
    return availability("inaccessible", "Git cannot read this repository",
      "Check access to the project and its Git metadata; permissions were not changed.")
  if "bad config" in message or "invalid config" in message:
    return availability("invalid_git", "Git configuration is malformed",
      "Inspect and correct the repository or user Git configuration before retrying.")
  if "invalid gitfile" in message:
    return availability("invalid_git", "The checkout's .git file is malformed",
      "Inspect the .git pointer and repair it using the original repository.")
  if linked and ("not a git repository" in message or "cannot chdir" in message or
      "gitfile does not point to a valid repository" in message):
    return availability("broken_worktree", "The linked checkout's Git metadata is unavailable",
      "Locate the original repository and repair this worktree's metadata; no files were removed.")
  if "bad object" in message or "bad ref" in message or "corrupt" in message:
    return availability("invalid_git", "Git objects or references are damaged",
      "Inspect and restore the repository metadata before running a campaign.")
  if "needed a single revision" in message or "unknown revision" in message:
    return availability("unborn", "Git could not resolve the requested commit",
      "Check that the intended branch has a commit before running a campaign.")
  availability("invalid_git", "Git metadata inspection failed (exit " & $code & ")",
    "Run the project diagnostic and inspect the local Git metadata; no automatic repair was attempted.")

proc gitEnvironment*(): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key notin ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
                  "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"]:
      result[key] = value
  addGithubHelper(result)
  result["GIT_TERMINAL_PROMPT"] = "0"
  result["GIT_PAGER"] = "cat"
  result["LC_ALL"] = "C"

proc git*(args: seq[string], path: string, timeout = 120): tuple[output: string, code: int] =
  runCmd(@["git"] & args, path, gitEnvironment(), timeout)

proc gitRaw(args: seq[string], path: string, timeout = 120): string =
  let response = git(args, path, timeout)
  if response.code != 0:
    let issue = gitIssue(response.output, response.code,
      fileExists(path / ".git") and not dirExists(path / ".git"))
    raise newException(OmniError, common.getStr(issue, "reason") & ". " &
      common.getStr(issue, "hint"))
  response.output

proc gitChecked*(args: seq[string], path: string, timeout = 120): string =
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

proc checkoutMarker(path: string): bool =
  dirExists(path / ".git") or fileExists(path / ".git") or
    symlinkExists(path / ".git")

proc bareMarker(path: string): bool =
  fileExists(path / "HEAD") and dirExists(path / "objects") and
    dirExists(path / "refs")

proc physicalPath(path: string): string =
  if path.len == 0: return ""
  result = absolutePath(expandTilde(path)).normalizedPath
  try: result = expandFilename(result).normalizedPath
  except OSError: discard

proc directoryIdentity(path: string): string =
  try:
    let information = getFileInfo(path)
    if information.kind == pcDir:
      result = $information.id.device & ":" & $information.id.file
  except OSError: discard

type CheckoutInspection = object
  path, identity, remote, branch: string
  health: JsonNode

proc inspectCheckout(path: string, allowParent = false): CheckoutInspection =
  result.health = availability("missing", "Project directory is missing",
    "Restore its directory, or discover its new location; the saved project was retained.")
  if path.len == 0 or '\0' in path: return
  result.path = physicalPath(path)
  try:
    if getFileInfo(result.path).kind != pcDir:
      result.health = availability("not_git", "Project path is not a directory",
        "Select the existing Git checkout directory.")
      return
  except OSError as error:
    if error.errorCode.int notin [ENOENT.int, ENOTDIR.int]:
      result.health = availability("inaccessible", "Project directory is inaccessible",
        "Check filesystem access to this directory; permissions were not changed.")
    return
  let linked = fileExists(result.path / ".git") and not dirExists(result.path / ".git")
  try:
    let bare = git(@["rev-parse", "--is-bare-repository"], result.path, 5)
    if bare.code != 0:
      result.health = gitIssue(bare.output, bare.code, linked)
      if "not a git repository" in bare.output.toLowerAscii and
          not checkoutMarker(result.path):
        result.health = availability("not_git", "Directory is no longer a Git checkout",
          "Restore its Git metadata or register the correct checkout path.")
      return
    let isBare = bare.output.strip == "true"
    if not isBare:
      let top = git(@["rev-parse", "--show-toplevel"], result.path, 5)
      if top.code != 0:
        result.health = gitIssue(top.output, top.code, linked)
        return
      let checkout = physicalPath(top.output.strip)
      if not allowParent and checkout != result.path:
        result.health = availability("not_git", "Registered directory is not the Git checkout root",
          "Register the existing checkout root explicitly.")
        return
      result.path = checkout
    let directory = git(@["rev-parse", "--absolute-git-dir"], result.path, 5)
    if directory.code != 0:
      result.health = gitIssue(directory.output, directory.code, linked)
      return
    let treeId = directoryIdentity(result.path)
    let gitId = directoryIdentity(physicalPath(directory.output.strip))
    if treeId.len > 0 and gitId.len > 0:
      # Common-dir alone would incorrectly merge distinct linked worktrees.
      result.identity = "tree:" & treeId & ";git:" & gitId
    if isBare:
      result.health = availability("bare", "Git repository has no working checkout",
        "Select or create its intended working checkout explicitly before testing.")
      return
    let branch = git(@["symbolic-ref", "--quiet", "--short", "HEAD"], result.path, 5)
    if branch.code notin [0, 1]:
      result.health = gitIssue(branch.output, branch.code, linked)
      return
    if branch.code == 0: result.branch = branch.output.strip
    let head = git(@["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], result.path, 5)
    var sha = ""
    if head.code == 0:
      sha = head.output.strip
    elif result.branch.len > 0:
      let reference = git(@["show-ref", "--verify", "--quiet", "refs/heads/" & result.branch], result.path, 5)
      if reference.code != 1:
        result.health = availability("invalid_git", "The checked-out branch does not resolve to a valid commit",
          "Inspect and restore its Git reference or missing objects before testing.")
        return
    else:
      result.health = availability("invalid_git", "Detached HEAD does not resolve to a valid commit",
        "Restore the intended commit or branch before testing.")
      return
    if sha.len == 0:
      result.health = availability("unborn", "Git checkout has no commit yet",
        "Create the first commit or select an existing branch explicitly before testing.")
    elif result.branch.len == 0:
      result.health = availability("detached", "Checkout is at a detached commit",
        "Use --offline for this commit, or select its intended branch explicitly before synchronization.", true)
    else:
      result.health = availability("ready", "Git checkout is ready",
        "Use --offline unless an origin is configured for synchronization.", true)
    result.health["head_sha"] = %sha
    result.health["branch"] = %result.branch
    let origin = git(@["remote", "get-url", "origin"], result.path, 5)
    if origin.code == 0:
      try:
        validateRepositoryUrl(origin.output.strip)
        result.remote = origin.output.strip
      except OmniError:
        if common.getStr(result.health, "status") == "ready":
          result.health["status"] = %"invalid_remote"
          result.health["reason"] = %"Origin URL is unsuitable for automatic synchronization"
          result.health["hint"] = %"Use an SSH URL or credential helper without embedded credentials, query parameters or unsupported protocols."
    elif origin.code != 2:
      result.health = gitIssue(origin.output, origin.code, linked)
      return
    if common.getStr(result.health, "status") == "ready" and result.remote.len > 0:
      result.health["syncable"] = %true
      result.health["hint"] = %"Online synchronization remains ff-only and preserves local changes."
  except CatchableError:
    result.health = availability("inaccessible", "Git could not inspect this project",
      "Check that Git is installed and the project filesystem is accessible.")

proc registeredAvailability(project: JsonNode, inspection: CheckoutInspection): JsonNode =
  result = parseJson($inspection.health)
  if getBool(result, "syncable"):
    let branch = common.getStr(project, "branch")
    let remote = common.getStr(project, "remote")
    if project.hasKey("branch") and branch != inspection.branch:
      result["syncable"] = %false
      result["reason"] = %"Checkout branch changed since registration"
      result["hint"] = %"Re-register this checkout explicitly to confirm its intended branch, or use --offline."
    elif project.hasKey("remote") and remote != inspection.remote:
      result["syncable"] = %false
      result["reason"] = %"Origin changed since registration"
      result["hint"] = %"Re-register this checkout explicitly to confirm its intended origin, or use --offline."

proc projectAvailability*(project: JsonNode): JsonNode =
  ## Safe live diagnostics; no remote requests, trust changes or repair actions.
  registeredAvailability(project, inspectCheckout(common.getStr(project, "path")))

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
  if project.hasKey("local_revision"): return common.getStr(project, "local_revision")
  gitChecked(@["rev-parse", "--verify", "HEAD^{commit}"], common.getStr(project, "path"))

proc suffixes*(config: JsonNode): seq[string] =
  if config.hasKey("suffixes"): strings(config["suffixes"]) else: @["work"]

proc matchedSuffix(folder: string, endings: seq[string]): string =
  let lower = folder.toLowerAscii
  for ending in endings:
    if ending.len > result.len and lower.endsWith(ending.toLowerAscii):
      result = ending

proc isWorkFolder(path: string, endings: seq[string]): bool =
  matchedSuffix(path.lastPathPart, endings).len > 0

proc localAvailability(path: string): JsonNode =
  if not dirExists(path):
    return availability("missing", "Dossier absent", "Restaurer le dossier du projet.")
  availability("local", "Projet local sans Git", "Ajouter les sources et une omnicard ou testcard.", true)

proc registerInspection(root: string, store: Store, inspection: CheckoutInspection,
    name: string, allowLocal = false): JsonNode =
  ensureState(root)
  let checkout = inspection.path
  if checkout.len == 0:
    raise newException(OmniError, "An existing project directory is required")
  var same = newJNull()
  for known in listProjects(store):
    if physicalPath(common.getStr(known, "path")) == checkout or
        (inspection.identity.len > 0 and
          common.getStr(known, "checkout_identity") == inspection.identity):
      same = known
      break
  let local = not checkoutMarker(checkout) and not bareMarker(checkout)
  if local and (not dirExists(checkout) or not (allowLocal or isWorkFolder(checkout, suffixes(loadConfig(root))))):
    raise newException(OmniError, common.getStr(inspection.health, "reason") & ". " &
      common.getStr(inspection.health, "hint"))
  var alias = name
  if same.kind != JNull:
    if alias.len > 0 and alias != common.getStr(same, "name"):
      raise newException(OmniError, "Checkout is already registered under another project name")
    alias = common.getStr(same, "name")
  elif alias.len == 0:
    let parentName = parentDir(checkout).lastPathPart
    let ending = matchedSuffix(parentName, suffixes(loadConfig(root)))
    alias = (if ending.len > 0 and parentName.len > ending.len:
      parentName[0 ..< parentName.len - ending.len] else: checkout.lastPathPart).toLowerAscii
    for candidate in [".omnitest.json", "omnitest.json"]:
      if fileExists(checkout / candidate):
        try:
          let manifestName = common.getStr(loadManifest(safePath(checkout, candidate)), "name")
          if validName(manifestName): alias = manifestName
        except OmniError: discard
        break
  if not validName(alias): raise newException(OmniError, "Project name must contain only letters, digits, dot, dash or underscore")
  let previous = getProject(store, alias)
  if previous.kind != JNull and same.kind == JNull:
    raise newException(OmniError, "Project name is already assigned to another checkout")
  result = if same.kind == JObject: parseJson($same)
    else: %*{"name": alias, "profile": alias, "manifest": ".omnitest.json",
      "branch": "", "remote": ""}
  result["path"] = %checkout
  if inspection.identity.len > 0: result["checkout_identity"] = %inspection.identity
  if inspection.identity.len > 0 and common.getStr(inspection.health, "status") in
      ["ready", "unborn", "detached", "invalid_remote"]:
    result["remote"] = %inspection.remote
    result["branch"] = %inspection.branch
  if local:
    result["local"] = %true
    result["availability"] = localAvailability(checkout)
  else:
    if result.hasKey("local"): result.delete("local")
    result["availability"] = registeredAvailability(result, inspection)
  try: result["manifest"] = %chooseManifest(result)
  except OmniError:
    # Keep a reference to the checkout even when its manifest path is unsafe;
    # manifest consumers still validate it before any read or execution.
    discard
  putProject(store, result)

proc registerPath*(root: string, store: Store, path, name: string): JsonNode =
  registerInspection(root, store, inspectCheckout(path, allowParent = true), name)

proc isEmptyDir*(path: string): bool =
  for kind, child in walkDir(path, checkDir = true): return false
  true

proc initProject*(root: string, store: Store, source, name: string,
                  parent = "", destination = ""): JsonNode =
  ## Accept a future project as well as a remote. Never take over an occupied path.
  let clone = source.contains("://") or source.startsWith("git@") or bareMarker(source)
  if clone: validateRepositoryUrl(source)
  let alias = if name.len > 0: name elif clone: repositoryName(source).toLowerAscii
              else: source.lastPathPart
  if not validName(alias): raise newException(OmniError, "Nom de projet invalide (lettres, chiffres, point, - ou _).")
  let bases = strings(loadConfig(root)["roots"])
  if parent.len > 0 and destination.len > 0:
    raise newException(OmniError, "Choisir --parent ou --dest.")
  var requested = destination
  if not clone and requested.len == 0 and '/' in source: requested = source
  if requested.len == 0 and parent.len == 0 and bases.len == 0:
    raise newException(OmniError, "Définir une racine avec omnitest set root DOSSIER.")
  let base = if requested.len > 0: parentDir(absolutePath(expandTilde(requested)).normalizedPath)
    elif parent.len > 0: absolutePath(expandTilde(parent)).normalizedPath
    else: absolutePath(expandTilde(bases[0])).normalizedPath
  let endings = suffixes(loadConfig(root))
  let folder = if requested.len > 0: base else: safePath(base, alias & endings[0])
  let target = if requested.len > 0: safePath(folder, requested.lastPathPart)
    elif clone: safePath(folder, repositoryName(source))
    else: folder
  let existing = getProject(store, alias)
  if existing.kind != JNull:
    if clone and common.getStr(existing, "remote") == source: return existing
    if not getBool(existing, "local") or common.getStr(existing, "path") notin [folder, target]:
      raise newException(OmniError, "Nom déjà enregistré. Choisir un autre nom avec --name.")
  if fileExists(target) or (clone and dirExists(target) and existing.kind == JNull and not isEmptyDir(target)):
    raise newException(OmniError, "Destination déjà occupée. Utiliser register pour un dépôt existant.")
  createDir(folder)
  if clone:
    let url = if bareMarker(source): absolutePath(source) else: source
    let args = @["clone", "--", url, target]
    var response = git(args, folder, 600)
    if response.code != 0 and authFailure(response.output) and promptGithub(url):
      response = git(args, folder, 600)
    if response.code != 0:
      raise newException(OmniError, "Clonage impossible. " & githubError(url))
  else:
    createDir(target)
  if clone and existing.kind != JNull and common.getStr(existing, "path") == folder:
    existing["path"] = %target
    putProject(store, existing)
  registerInspection(root, store, inspectCheckout(target), alias, allowLocal = true)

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

proc permittedLink(target, base: string): bool =
  if target != base and not target.startsWith(base & DirSep): return false
  var ancestor = target
  while ancestor != base:
    if skipDiscoveryDirectory(ancestor): return false
    if ancestor != target and checkoutMarker(ancestor): return false
    let parent = parentDir(ancestor)
    if parent == ancestor: return false
    ancestor = parent
  true

proc discoveryDirectories(path, base: string, quiet: bool): seq[string] =
  try:
    for kind, child in walkDir(path, checkDir = true):
      if skipDiscoveryDirectory(child): continue
      if kind == pcDir:
        result.add child
      elif kind == pcLinkToDir:
        # A link to an in-root checkout is another spelling of that checkout.
        # Do not follow links to foreign trees, environments or containers.
        let target = physicalPath(child)
        if checkoutMarker(target) and permittedLink(target, base) and target notin result:
          result.add target
  except OSError:
    discoveryNote(path, "Cannot scan directory; check filesystem access", quiet)
  result.sort()

proc collectCheckouts(path, base, statePath: string, quiet: bool, endings: seq[string],
    candidates: var seq[string], visited: var HashSet[string]) =
  if path == statePath: return
  let identity = directoryIdentity(path)
  if identity.len > 0:
    if identity in visited: return
    visited.incl identity
  if checkoutMarker(path) or bareMarker(path):
    candidates.add path
    # A submodule or vendored checkout belongs to its containing project.
    return
  let before = candidates.len
  for child in discoveryDirectories(path, base, quiet):
    collectCheckouts(child, base, statePath, quiet, endings, candidates, visited)

  # A Work wrapper normally denotes its checkout. Empty and non-Git
  # projects must be addressable before the first commit as well.
  if isWorkFolder(path, endings) and candidates.len == before:
    candidates.add path

proc discoveryAlias(folder: string, trim = ""): string =
  var source = folder.toLowerAscii
  if trim.len > 0 and source.len > trim.len:
    source.setLen(source.len - trim.len)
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
  let endings = suffixes(config)
  let statePath = expandFilename(root).normalizedPath
  var knownPaths = initTable[string, JsonNode]()
  var knownIdentities = initTable[string, JsonNode]()
  var usedNames = initHashSet[string]()
  var oldWrappers = initHashSet[string]()
  var seen = initHashSet[string]()
  var included = initHashSet[string]()
  var visited = initHashSet[string]()
  var discovered: seq[JsonNode] = @[]
  for known in listProjects(store):
    if known.hasKey("previous_wrappers"):
      for path in strings(known["previous_wrappers"]): oldWrappers.incl path
    let inspection = inspectCheckout(common.getStr(known, "path"))
    let refreshed = parseJson($known)
    if getBool(known, "local") and checkoutMarker(inspection.path):
      refreshed.delete("local")
      refreshed["branch"] = %inspection.branch
      refreshed["remote"] = %inspection.remote
    refreshed["availability"] = if getBool(refreshed, "local"):
        localAvailability(inspection.path) else: registeredAvailability(refreshed, inspection)
    if inspection.identity.len > 0:
      refreshed["checkout_identity"] = %inspection.identity
      refreshed["path"] = %inspection.path
    if $refreshed != $known: putProject(store, refreshed)
    knownPaths[physicalPath(common.getStr(refreshed, "path"))] = refreshed
    let identity = common.getStr(refreshed, "checkout_identity")
    if identity.len > 0 and not knownIdentities.hasKey(identity):
      knownIdentities[identity] = refreshed
    usedNames.incl common.getStr(refreshed, "name").toLowerAscii

  proc includeProject(project: JsonNode) =
    let name = common.getStr(project, "name")
    if name notin included:
      included.incl name
      discovered.add project

  proc alreadyDiscovered(path: string): bool =
    for checkout in seen:
      if path == checkout or path.startsWith(checkout & DirSep): return true

  proc registerGroup(workspace: string, candidates: seq[string]) =
    for candidate in candidates:
      if alreadyDiscovered(candidate): continue
      seen.incl candidate
      if knownPaths.hasKey(candidate):
        includeProject(knownPaths[candidate])
        continue
      if candidate == workspace and isWorkFolder(candidate, endings) and not checkoutMarker(candidate) and
          not bareMarker(candidate):
        if candidate in oldWrappers and isEmptyDir(candidate): return
        for path in knownPaths.keys:
          if path.startsWith(candidate & DirSep): return
      let inspection = inspectCheckout(candidate)
      if inspection.identity.len > 0 and knownIdentities.hasKey(inspection.identity):
        var known = knownIdentities[inspection.identity]
        if common.getStr(known["availability"], "status") == "missing":
          let previousPath = common.getStr(known, "path")
          let moved = parseJson($known)
          if isWorkFolder(parentDir(previousPath), endings):
            if not moved.hasKey("previous_wrappers"): moved["previous_wrappers"] = newJArray()
            moved["previous_wrappers"].add(%parentDir(previousPath))
          moved["path"] = %inspection.path
          moved["availability"] = registeredAvailability(moved, inspection)
          putProject(store, moved)
          knownPaths.del(previousPath)
          known = moved
          knownIdentities[inspection.identity] = moved
          discoveryNote(candidate, "Existing checkout moved; retained alias " &
            $(%common.getStr(moved, "name")) & " and its profile", quiet)
        knownPaths[candidate] = known
        includeProject(known)
        continue
      # A direct checkout keeps its directory's name. A wrapper, at any
      # depth, gives its alias to the only checkout below it.
      let groupAlias = discoveryAlias(workspace.lastPathPart,
        if candidate != workspace: matchedSuffix(workspace.lastPathPart, endings) else: "")
      let repoAlias = discoveryAlias(candidate.lastPathPart)
      var preferred = (if isWorkFolder(candidate, endings) and not checkoutMarker(candidate):
          discoveryAlias(candidate.lastPathPart, matchedSuffix(candidate.lastPathPart, endings))
        elif workspace.lastPathPart.toLowerAscii in endings: repoAlias
        elif candidates.len == 1: groupAlias else:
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
        let project = registerInspection(root, store, inspection, alias)
        knownPaths[common.getStr(project, "path")] = project
        if inspection.identity.len > 0: knownIdentities[inspection.identity] = project
        usedNames.incl common.getStr(project, "name").toLowerAscii
        includeProject(project)
        if alias != preferred:
          discoveryNote(candidate, "Alias " & $(%preferred) &
            " is already in use; registered as " & $(%alias), quiet)
        if not getBool(project, "local") and common.getStr(inspection.health, "status") notin ["ready", "detached", "unborn", "bare"]:
          discoveryNote(candidate, common.getStr(inspection.health, "reason") & ". " &
            common.getStr(inspection.health, "hint"), quiet)
      except CatchableError as error:
        discoveryNote(candidate, "Could not register checkout: " & error.msg, quiet)

  var bases: seq[string] = @[]
  for configured in strings(config["roots"]):
    let requested = absolutePath(expandTilde(configured)).normalizedPath
    if not dirExists(requested):
      discoveryNote(requested,
        "Root is missing or inaccessible; no directories were scanned", quiet)
      continue
    try:
      let base = expandFilename(requested).normalizedPath
      if base notin bases: bases.add base
    except OSError:
      discoveryNote(requested, "Cannot resolve root; check filesystem access", quiet)
  # An enclosing configured root must run before any overlapping inner root.
  bases.sort()
  for base in bases:
    if base == statePath or alreadyDiscovered(base): continue
    let installation = common.getStr(config, "installation", installationRoot())
    let parentOfInstallation = parentDir(installation) == base
    if not parentOfInstallation and (checkoutMarker(base) or bareMarker(base)):
      registerGroup(base, @[base])
    else:
      for workspace in discoveryDirectories(base, base, quiet):
        if workspace == installation / "projects" or (workspace == installation and not checkoutMarker(workspace)):
          continue
        if workspace == statePath or alreadyDiscovered(workspace): continue
        var candidates: seq[string] = @[]
        collectCheckouts(workspace, base, statePath, quiet, endings, candidates, visited)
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
  let workspace = safePath(base, alias & suffixes(config)[0])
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
  let health = projectAvailability(project)
  if not getBool(health, "syncable"):
    raise newException(OmniError, common.getStr(health, "reason") & ". " &
      common.getStr(health, "hint"))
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
    discard gitChecked(@["-c", "core.hooksPath=/dev/null", "merge", "--ff-only", "--no-edit",
      "--no-autostash", "--no-overwrite-ignore", expected], path)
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
  # Cards are frozen separately. Generated files in a private copy are
  # outputs, whereas changes to tracked inputs still invalidate a resume.
  let card = project.hasKey("card_inputs")
  if project.hasKey("local_revision"):
    if not dirExists(path): raise newException(OmniError, "Dossier de test absent.")
    var snapshot = ""
    for item in strings(project["local_files"]):
      let file = safePath(path, item)
      snapshot.add(item & ":" & ($secureHashFile(file)) & "\n")
    return digest(snapshot)
  let filename = if card: "" else: chooseManifest(project)
  let spec = if card: newJObject() else: loadManifest(safePath(path, filename))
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
  let otherRaw = if card: "" else: gitRaw(@["ls-files", "--others", "--exclude-standard", "-z"], path)
  for item in otherRaw.split('\0'):
    if item.len == 0 or item in tracked: continue
    var excluded = false
    for generated in exclusions:
      if under(item, generated): excluded = true
    if not excluded or item == filename: files.add item
  if not card and filename notin tracked and filename notin files:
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
  if manifest["cleanup"]["paths"].len == 0: return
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

proc advanceBranch*(project: JsonNode, checkOnly = false): JsonNode =
  ## Caller holds the project locks and has already fetched this origin.
  let health = projectAvailability(project)
  if not getBool(health, "syncable"):
    raise newException(OmniError, common.getStr(health, "reason") & " " & common.getStr(health, "hint"))
  let path = common.getStr(project, "path")
  let branch = common.getStr(project, "branch")
  let previous = currentSha(project)
  let target = git(@["rev-parse", "--verify", "refs/remotes/origin/" & branch & "^{commit}"], path)
  if target.code != 0:
    raise newException(OmniError, "La branche enregistrée est absente de origin. Dossier conservé.")
  let sha = target.output.strip
  result = %*{"project": project["name"], "previous": previous, "target": sha, "branch": branch}
  if previous == sha:
    result["status"] = %"up_to_date"
    return
  if gitChecked(@["status", "--porcelain", "--untracked-files=normal"], path).len > 0 or
      git(@["merge-base", "--is-ancestor", "HEAD", sha], path).code != 0:
    raise newException(OmniError, "Références actualisées. Modifications locales ou historique divergent, dossier conservé.")
  if checkOnly:
    result["status"] = %"available"
    return
  discard gitChecked(@["-c", "core.hooksPath=/dev/null", "merge", "--ff-only", "--no-edit",
    "--no-squash", "--no-autostash", "--no-overwrite-ignore", sha], path)
  if currentSha(project) != sha: raise newException(OmniError, "La révision mise à jour est inattendue.")
  result["status"] = %"updated"

proc updateRefs*(project: JsonNode, fastForward: bool) =
  ## Only GitHub and local filesystem origins participate in card synchronization.
  let remote = common.getStr(project, "remote")
  if not (isGithub(remote) or localRemote(remote)): return
  let health = projectAvailability(project)
  if not getBool(health, "syncable"):
    raise newException(OmniError, common.getStr(health, "reason") & " " & common.getStr(health, "hint"))
  let path = common.getStr(project, "path")
  let args = @["-c", "core.hooksPath=/dev/null", "fetch", "--no-write-fetch-head",
    "--no-recurse-submodules", "--prune", "origin", "+refs/heads/*:refs/remotes/origin/*"]
  var response = git(args, path)
  if response.code != 0 and authFailure(response.output) and promptGithub(remote):
    response = git(args, path)
  if response.code != 0:
    raise newException(OmniError, "Actualisation impossible. " & githubError(remote) &
      " Utiliser --offline pour les versions locales.")
  if fastForward: discard advanceBranch(project)
