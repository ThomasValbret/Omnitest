## Discover contracts without checking out their branches. Each numbered
## execution is translated to a normal v1 campaign, using the existing worker,
## locks, journal, reporting and recovery machinery.
import std/[json, os, strutils, algorithm, tables]
import ./[common, projects, storage, cardspec, cardkeys, manifest, runtime, github]
import ./backends/tmux
import ./updates, ./selfupdate, ./yek, ./proof_depth, ./capacity

type
  Card* = object
    fields*, source*: JsonNode
    order: int64
  CardScan* = object
    cards*: seq[Card]
    errors*: seq[string]

proc setting*(project: JsonNode, key: string, fallback = ""): string =
  if not project.hasKey("settings"): return fallback
  common.getStr(project["settings"], key, fallback)

proc validateBranch*(branch: string) =
  if branch.len == 0 or branch.startsWith("-") or
      runCmd(@["git", "check-ref-format", "refs/heads/" & branch]).code != 0:
    raise newException(OmniError, "Nom de branche Git invalide.")

proc projectOptions*(project: JsonNode): JsonNode =
  if project.hasKey("settings"): return project["settings"].copy
  newJObject()

proc localCard(value: string): string =
  if value.len > 0 and value.allCharsInSet(IdentChars + {'-'}):
    return safePath(sourceRoot(), "examples" / value / "omnicard.json")
  result = absolutePath(expandTilde(value)).normalizedPath
  if not isCard(result.lastPathPart):
    raise newException(OmniError, "Indiquez un nom intégré ou un fichier omnicard ou testcard.")

proc scanCards*(root: string, project: JsonNode, offline: bool, fetch = true): CardScan =
  let path = common.getStr(project, "path")
  let name = common.getStr(project, "name")
  if not dirExists(path): raise newException(OmniError, "Dossier du projet absent. Vérifier omnitest list.")
  let local = getBool(project, "local")
  let main = common.getStr(project, "branch")
  let remote = common.getStr(project, "remote")
  let sync = not local and not offline and (isGithub(remote) or localRemote(remote))
  if sync and fetch: updateRefs(project, false, cardsOnly = true)
  let useUpstream = sync and main.len > 0 and
    git(@["merge-base", "--is-ancestor", "HEAD", "refs/remotes/origin/" & main], path).code == 0
  var byNumber = initTable[int, Card]()
  var errors: seq[string]
  proc accept(filename, data, blob, branch: string, stamp: int64, directory = "") =
    try:
      let fields = parseCard(data, filename, name, alias = projectLabel(project))
      if fields.hasKey("branch"):
        let target = common.getStr(fields, "branch")
        if target == "HEAD" or target.startsWith("refs/"):
          raise newException(OmniError, "Indiquer le nom de la branche à tester, par exemple feature/demo.")
        validateBranch(target)
      if fields.hasKey("recipe") and fields.hasKey("key_file") and branch.len > 0:
        raise newException(OmniError, "Définissez le chemin de clés dans la configuration locale du projet.")
      let n = getInt(fields, "number")
      let source = %*{"filename": filename, "directory": (if directory.len == 0: path else: directory), "branch": branch,
                      "blob": blob, "fingerprint": digest(data.strip)}
      if n notin byNumber or stamp > byNumber[n].order:
        byNumber[n] = Card(fields: fields, source: source, order: stamp)
      elif stamp == byNumber[n].order and byNumber[n].fields != fields:
        errors.add("Numéro " & $n & " ambigu. Donner un numéro distinct à chaque fiche.")
        byNumber[n].fields = newJNull()
    except OmniError as error: errors.add(filename & " — " & error.msg)
    except CatchableError: errors.add(filename & " — format invalide.")
  # A local setting can select a card outside the checkout. Never put its
  # contents or an API key in the project registry.
  let configuredCard = setting(project, "card")
  if configuredCard.len > 0:
    try:
      let file = localCard(configuredCard)
      accept(file.lastPathPart, readCardFile(file), "", "", high(int64), parentDir(file))
    except CatchableError: errors.add("Fiche locale configurée introuvable. Vérifier omnitest config " & name & " card.")
  # A local contract can also live beside the checkout in <alias><suffix>.
  let wrapper = parentDir(path)
  if not local and wrapper.lastPathPart.len > 0:
    for suffix in suffixes(loadConfig(root)):
      if wrapper.lastPathPart.toLowerAscii != projectLabel(project).toLowerAscii & suffix: continue
      for kind, file in walkDir(wrapper, relative = true, checkDir = true):
        if not isCard(file): continue
        try:
          let data = readCardFile(wrapper / file)
          accept(file, data, "", "", high(int64), wrapper)
        except CatchableError: errors.add(file & " — lecture impossible dans le dossier parent.")
  var files: seq[string]
  for kind, file in walkDir(path, relative = true, checkDir = true):
    if isCard(file): files.add file
  files.sort()
  let gitProject = not local and (fileExists(path / ".git") or dirExists(path / ".git"))
  for file in files:
    try:
      let contents = readCardFile(path / file)
      var stamp = high(int64)
      if gitProject and git(@["ls-files", "--error-unmatch", "--", file], path).code == 0 and
          git(@["diff", "--quiet", "HEAD", "--", file], path).code == 0:
        # A newer remote commit can replace or delete a tracked contract.
        if useUpstream: continue
        stamp = parseBiggestInt(gitChecked(@["log", "-1", "--format=%ct", "HEAD", "--", file], path))
      accept(file, contents, "", "", stamp)
    except CatchableError: errors.add(file & " — lecture impossible. Vérifier le fichier et ses droits.")
  if gitProject:
    let configured = setting(project, "card_branch", common.getStr(loadConfig(root), "card_branch"))
    var branches = if configured.len > 0: @[configured]
      else: @["omnicard", "testcard", "omnicards", "testcards", "omnitest", "cards"]
    if useUpstream and main notin branches: branches.add main
    let refs = gitChecked(@["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes/origin"], path).splitLines
    for branch in branches:
      if branch == main and not useUpstream: continue
      let upstream = "refs/remotes/origin/" & branch
      let head = "refs/heads/" & branch
      let reference = if upstream in refs and not offline: upstream elif head in refs: head
        elif upstream in refs: upstream else: ""
      if reference.len == 0:
        if branch == configured: errors.add("Branche de fiches introuvable. Vérifier card_branch.")
        continue
      if reference == "refs/heads/" & main: continue
      for entry in gitChecked(@["ls-tree", reference], path).splitLines:
        let parts = entry.split('\t', 1)
        if parts.len != 2 or not isCard(parts[1]): continue
        let info = parts[0].splitWhitespace
        if info.len != 3 or info[0] notin ["100644", "100755"]: continue
        let filename = parts[1]
        let stamp = parseBiggestInt(gitChecked(@["log", "-1", "--format=%ct", reference, "--", filename], path))
        let data = gitChecked(@["cat-file", "blob", info[2]], path)
        accept(filename, data, info[2], branch, stamp)
  for card in byNumber.values:
    if card.fields.kind == JObject: result.cards.add card
  result.cards.sort(proc(a, b: Card): int = cmp(getInt(a.fields, "number"), getInt(b.fields, "number")))
  result.errors = errors

const
  LocalHeads = "refs/heads/"
  OriginHeads = "refs/remotes/origin/"
  OriginTags = "refs/omnitest/tags/"

type CardRevision = tuple[sha, reference: string]

proc branchName*(reference: string): string =
  for prefix in [OriginHeads, LocalHeads]:
    if reference.startsWith(prefix): return reference[prefix.len .. ^1]

proc defaultReference(project: JsonNode, offline: bool): string =
  ## A branch named main wins, even if a different branch is checked out.
  ## Use the remote's advertised HEAD, not an arbitrary local branch, when
  ## the fetched repository has no main (e.g. a master or trunk repository).
  let path = common.getStr(project, "path")
  proc exists(reference: string): bool =
    let status = git(@["show-ref", "--verify", "--quiet", reference], path).code
    if status notin [0, 1]:
      raise newException(OmniError, "Impossible de vérifier les branches Git.")
    status == 0
  if not offline and canUpdate(project):
    if exists(OriginHeads & "main"): return OriginHeads & "main"
    let head = git(@["ls-remote", "--symref", "origin", "HEAD"], path)
    if head.code == 0:
      for line in head.output.splitLines:
        if line.startsWith("ref: " & LocalHeads) and line.endsWith("\tHEAD"):
          let name = line[("ref: " & LocalHeads).len ..< line.len - 5]
          validateBranch(name)
          if exists(OriginHeads & name): return OriginHeads & name
    raise newException(OmniError, "Branche par défaut de origin introuvable. Préciser branch sur la fiche.")
  if exists(LocalHeads & "main"): return LocalHeads & "main"
  if offline and canUpdate(project):
    if exists(OriginHeads & "main"): return OriginHeads & "main"
    let cached = git(@["symbolic-ref", "--quiet", OriginHeads & "HEAD"], path)
    if cached.code == 0 and cached.output.strip.startsWith(OriginHeads) and exists(cached.output.strip):
      return cached.output.strip
  # A local repository without an origin designates its branch with HEAD.
  let local = git(@["symbolic-ref", "--quiet", "HEAD"], path)
  if local.code == 0: return local.output.strip
  raise newException(OmniError, "Branche par défaut introuvable. Préciser branch ou version sur la fiche.")

proc resolveVersion(project: JsonNode, fields: JsonNode, offline: bool): CardRevision =
  let version = common.getStr(fields, "version")
  let target = common.getStr(fields, "branch")
  let path = common.getStr(project, "path")
  if getBool(project, "local") or (project.hasKey("availability") and
      common.getStr(project["availability"], "status") == "unborn"):
    if version.len > 0 or target.len > 0: raise newException(OmniError, "Version demandée sans historique Git. Créer un premier commit.")
    return
  let pinned = version.len in [40, 64] and version.allCharsInSet(HexDigits)
  var refs: seq[string]
  if pinned:
    # A branch or tag spelling the same hexadecimal string cannot override
    # an exact commit, including the version in an approved generated card.
    refs.add version
  elif target.len == 0 and version.len == 0:
    if getBool(fields, "test_dir"): refs.add "HEAD"
    else: refs.add defaultReference(project, offline)
  else:
    let refname = if target.len > 0: target else: version
    if refname.startsWith("-") or refname.contains(':'):
      raise newException(OmniError, "Référence Git invalide.")
    let tag = if version.startsWith("refs/tags/"): version["refs/tags/".len .. ^1] else: version
    if not offline and canUpdate(project):
      refs.add OriginHeads & refname
      if tag.len > 0: refs.add OriginTags & tag
    # A branch request must never select a tag or revision expression.
    refs.add(if target.len > 0: LocalHeads & target else: version)
    if offline or version.len > 0: refs.add OriginHeads & refname
    if offline and tag.len > 0: refs.add OriginTags & tag
  for reference in refs:
    let resolved = git(@["rev-parse", "--verify", "--quiet", "--end-of-options", reference & "^{commit}"], path)
    if resolved.code == 0 and (not pinned or resolved.output.strip == version.toLowerAscii):
      return (resolved.output.strip, reference)
  if pinned and not offline and canUpdate(project):
    # A shallow checkout can lack an older commit even after fetching the
    # branch heads. Only request a full object ID, never an arbitrary refspec.
    let fetched = git(@["-c", "core.hooksPath=/dev/null", "fetch", "--no-recurse-submodules",
      "--no-tags", "--no-write-fetch-head", "origin", version], path, 600)
    if fetched.code == 0 and gitChecked(@["rev-parse", "--verify", version & "^{commit}"], path) == version.toLowerAscii:
      return (version.toLowerAscii, version)
  if target.len > 0: raise newException(OmniError, "Branche à tester introuvable. Vérifier le champ branch et les références disponibles.")
  raise newException(OmniError, "Version Git introuvable. Vérifier version, les branches et les tags.")

proc localFiles(base, directory: string, files: var seq[string]) =
  for kind, path in walkDir(directory, checkDir = true):
    let leaf = path.lastPathPart
    if leaf in [".git", ".sec", ".venv", "node_modules", "__pycache__", ".pytest_cache",
                ".env", "keys.md", "nimcache", "nimbledeps", ".nimble"] or isCard(leaf): continue
    if kind == pcDir: localFiles(base, path, files)
    if kind == pcFile: files.add relativePath(path, base)

proc workspace(project: JsonNode, fields: JsonNode, sha, installation, session: string,
               fromBranch: bool, folder = ""): JsonNode =
  let source = common.getStr(project, "path")
  let name = if folder.len > 0: folder else: projectLabel(project)
  let custom = common.getStr(fields, "test_dir")
  var target = safePath(installation, "projects" / name / session)
  if getBool(fields, "test_dir"): target = source
  elif custom.len > 0:
    if expandTilde(custom).isAbsolute and not fromBranch:
      target = absolutePath(expandTilde(custom)).normalizedPath
    else: target = safePath(source, custom)
  if ".git" in target.split(DirSep):
    raise newException(OmniError, "Le dossier de test ne peut pas être dans les métadonnées Git.")
  if symlinkExists(target) or fileExists(target):
    raise newException(OmniError, "Le dossier de test doit être un dossier ordinaire.")
  let existing = dirExists(target) and not isEmptyDir(target)
  result = project.copy
  result["path"] = %target
  if sha.len > 0:
    if not existing:
      createDir(target)
      discard gitChecked(@["init", "--quiet"], target)
      discard gitChecked(@["fetch", "--quiet", "--no-tags", "--no-recurse-submodules", source, sha], target, 600)
      discard gitChecked(@["-c", "core.hooksPath=/dev/null", "checkout", "--detach", sha], target)
    elif not dirExists(target / ".git") and not fileExists(target / ".git"):
      if fields.hasKey("version") or fields.hasKey("branch"): raise newException(OmniError, "Le dossier de test ne permet pas de vérifier la version Git.")
    elif currentSha(result) != sha:
      raise newException(OmniError, "Version différente dans le dossier existant. Utiliser une copie isolée ou la révision déjà extraite.")
    if dirExists(target / ".git") or fileExists(target / ".git"): return
  let base = if existing: target else: source
  var files: seq[string]
  localFiles(base, base, files)
  files.sort()
  if not existing:
    createDir(target)
    for file in files:
      let output = safePath(target, file)
      createDir(parentDir(output))
      copyFileWithPermissions(base / file, output)
  result["local_files"] = %files
  result["local_revision"] = %"local"
  result["local_revision"] = %("local-" & projectSnapshot(result))

proc planCheckout*(root: string, project, binding: JsonNode, expected = "",
                   expectedRef = ""): JsonNode =
  ## Manual preparation and already-issued in-place receipts keep their path.
  ## New recipe cards, including unqualified ones, always use a detached copy.
  if binding == nil or (expected.len > 0 and expectedRef.len == 0 and not binding.hasKey("branch")):
    return project
  let revision = resolveVersion(project, binding, false)
  if revision.sha.len == 0:
    raise newException(OmniError, "Un plan exige une révision Git validée.")
  # Older branch receipts used the physical ID. New plans use the short
  # project folder and distinguish legacy IDs inside it to avoid collisions.
  let registered = common.getStr(project, "name")
  let folder = if expected.len > 0 and expectedRef.len == 0: registered else: projectLabel(project)
  let suffix = if folder == registered: "" else: "-" & digest(registered)[0 .. 9]
  let session = "plan-" & $getInt(binding, "number") & "-" & revision.sha & suffix
  let installation = common.getStr(loadConfig(root), "installation", installationRoot())
  if expected.len > 0 and (revision.sha != expected or
      (expectedRef.len > 0 and revision.reference != expectedRef) or not dirExists(safePath(installation,
      "projects" / folder / session / ".git"))):
    raise newException(OmniError, "La branche ou le dossier du plan a changé. Préparer un nouveau plan.")
  result = workspace(project, %*{"version": revision.sha}, revision.sha, installation, session, true, folder)
  result["plan_ref"] = %revision.reference

proc cardManifest*(fields: JsonNode, path, name: string, publish: bool): JsonNode =
  let custom = fields.hasKey("command") or fields.hasKey("commands")
  let stop = getBool(fields, "stop_on_error")
  let timeout = getInt(fields, "timeout_seconds", 600)
  var spec = %*{"schema_version": 1, "name": name, "prepare": [], "tests": [],
                "environment": {"values": {}}, "publication": {"enabled": publish}}
  let env = common.getStr(fields, "environment").toLowerAscii
  if fields.hasKey("environment") and fields["environment"].kind == JObject:
    spec["environment"]["values"] = fields["environment"]
  var usesPytest = env == "pytest"
  let commands = if fields.hasKey("commands"): fields["commands"] else: newJArray()
  if fields.hasKey("command"): commands.add(fields["command"])
  for command in commands:
    let argv = strings(command)
    if argv[0].lastPathPart == "pytest" or (argv.len >= 3 and argv[1] == "-m" and argv[2] == "pytest"):
      usesPytest = true
  var python = env in ["python", "python3", "pytest", "venv", "unittest"] or
    (env in ["", "auto"] and usesPytest)
  var nimble = env in ["nim", "nimble"]
  if env notin ["", "auto", "system"] and not python and not nimble:
    raise newException(OmniError, "Environnement inconnu. Choisir auto, system, nimble, python, pytest ou unittest.")
  if not custom and not python and not nimble:
    for file in walkFiles(path / "*.nimble"): nimble = true
    for file in ["requirements.txt", "requirements-test.txt", "pytest.ini", "setup.py", "pyproject.toml"]:
      if fileExists(path / file): python = true
    for file in walkFiles(path / "test_*.py"): python = true
    if dirExists(path / "tests"):
      for file in walkDirRec(path / "tests"):
        if file.endsWith(".py"): python = true
    if not python and not nimble:
      spec = defaultManifest(path, name)
      spec["publication"] = %*{"enabled": publish}
  var previous: seq[string]
  proc step(id: string, args: seq[string]) =
    spec["prepare"].add(%*{"id": id, "argv": args, "depends_on": previous, "timeout_seconds": timeout})
    previous = @[id]
  if nimble:
    step("nim-deps", @["nimble", "install", "--depsOnly", "-y"])
    if not custom:
      var args = @["nimble", "test", "-y"]
      if not stop: args.add "--continue"
      spec["tests"].add(%*{"id": "nimble", "argv": args, "timeout_seconds": timeout})
    previous.setLen(0)
  if python:
    let venv = safePath(path, ".venv")
    let py = venv / "bin/python"
    step("python-env", @["python3", "-m", "venv", ".venv"])
    spec["environment"]["values"]["VIRTUAL_ENV"] = %venv
    spec["environment"]["values"]["PATH"] = %(venv / "bin" & ":" & getEnv("PATH"))
    for file in ["requirements.txt", "requirements-test.txt"]:
      if fileExists(path / file): step("install-" & file, @[py, "-m", "pip", "install", "-r", file])
    if usesPytest or (not custom and env != "unittest"):
      step("pytest-deps", @[py, "-m", "pip", "install", "pytest"])
    if not custom:
      if env == "unittest":
        var args = @[py, "-m", "unittest", "discover", "-s", if dirExists(path / "tests"): "tests" else: "."]
        if stop: args.add "-f"
        spec["tests"].add(%*{"id": "python", "argv": args, "timeout_seconds": timeout})
      else:
        spec["suites"] = %*[{"id": "pytest", "adapter": "pytest", "argv": [py, "-m", "pytest"],
          "paths": ["."], "granularity": "case", "timeout_seconds": timeout}]
  if fields.hasKey("prepare"): step("card-prepare", strings(fields["prepare"]))
  for index, command in commands.getElems:
    let id = if fields.hasKey("command"): "card" else: "test-" & $(index + 1)
    var args = strings(command)
    if stop and (args[0].lastPathPart == "pytest" or
        (args.len >= 3 and args[1] == "-m" and args[2] == "pytest")):
      args.add "-x"
    spec["tests"].add(%*{"id": id, "argv": args, "timeout_seconds": timeout})
  validateManifest(spec)

proc destination(config, project, fields: JsonNode, offline: bool): JsonNode =
  let remote = common.getStr(project, "remote")
  let source = common.getStr(project, "path")
  let installation = common.getStr(config, "installation", installationRoot())
  var repo = common.getStr(config, "card_results", common.getStr(config, "results_repository"))
  var branch = common.getStr(config, "results_branch", "results")
  if repo.len == 0 or (not localRemote(repo) and (offline or not isGithub(remote))):
    repo = installation
  if getBool(fields, "results_branch") or common.getStr(fields, "results_branch").len > 0:
    branch = common.getStr(fields, "results_branch", "omnitest-results")
    if branch == common.getStr(project, "branch") or branch in ["main", "master", "HEAD"]:
      raise newException(OmniError, "La branche des résultats doit être distincte des sources.")
    if getBool(project, "local"):
      raise newException(OmniError, "Projet sans Git. Omettre results_branch pour publier localement dans Omnitest.")
    repo = if (isGithub(remote) and not offline) or localRemote(remote): remote else: source
  if repo.startsWith("./") or repo.startsWith("../"): repo = absolutePath(repo, source).normalizedPath
  if repo == installation and not dirExists(repo / ".git") and not fileExists(repo / ".git"):
    # A source archive without Git history has no results branch of its own.
    # Give it a dedicated local results repository without taking over its tree.
    repo = safePath(installation, "projects/results.git")
    if not dirExists(repo):
      createDir(parentDir(repo))
      discard gitChecked(@["init", "--bare", repo], installation)
  validateBranch(branch)
  validateRepositoryUrl(repo)
  %*{"results_repository": repo, "results_branch": branch}

proc prepareCard*(root: string, store: Store, project: JsonNode, card: Card,
                  previous, alternative: string, offline, publish: bool,
                  approval: JsonNode = nil): JsonNode =
  if card.fields.hasKey("recipe") or card.fields.hasKey("budget_usd"):
    raise newException(OmniError, "Une recette exige un plan vérifié et une approbation.")
  let config = loadConfig(root)
  let name = common.getStr(project, "name")
  let fields = card.fields.copy
  for key, value in projectOptions(project):
    if approval != nil: break
    if key == "version" and fields.hasKey("branch"): continue
    if key in ["card", "card_branch"] or (key == "command" and fields.hasKey("commands")): continue
    if not fields.hasKey(key) or (key == "providers" and fields[key].len == 0): fields[key] = value
  let fromBranch = common.getStr(card.source, "branch").len > 0
  let metadata = if publish: destination(config, project, fields, offline)
    else: %*{"results_repository": common.getStr(config, "installation", installationRoot()), "results_branch": "results"}
  let session = projectLabel(project).replace('.', '-') & "-" & $getInt(fields, "number") & "-" & newId("s")[^10..^1]
  metadata["number"] = fields["number"]
  metadata["stop_on_error"] = %getBool(fields, "stop_on_error")
  metadata["masked_logs"] = %true
  metadata["session"] = %session
  metadata["after"] = %previous
  let inputs = %*{"providers": fields["providers"], "session": session}
  if approval != nil:
    # A planned runner owns credential loading, including project scope. Do
    # not inject credentials or parse the user's key file on its behalf.
    inputs["selected"] = newJArray()
    inputs["approval"] = approval
    metadata["plan_sha256"] = approval["plan_sha256"]
  else:
    inputs["key_file"] = %keySource(root, common.getStr(card.source, "directory"), fields,
      not fromBranch or not card.fields.hasKey("key_file"))
    inputs["explicit"] = %fields.hasKey("key_file")
    if project.hasKey("secrets_section"):
      inputs["secrets_section"] = %credentialSection(project)
    if fields.hasKey("api_key"):
      inputs["inline"] = card.source
      inputs["inline"]["project_label"] = %projectLabel(project)
    chooseKeys(inputs, name, alternative)
  if fields.hasKey("branch"): metadata["test_branch"] = fields["branch"]
  if approval != nil and approval.hasKey("test_branch"): metadata["test_branch"] = approval["test_branch"]
  let revision = resolveVersion(project, fields, offline or approval != nil)
  let branch = branchName(revision.reference)
  if branch.len > 0 and not metadata.hasKey("test_branch"): metadata["test_branch"] = %branch
  let copy = workspace(project, fields, revision.sha, common.getStr(config, "installation", installationRoot()),
                       session, fromBranch and card.fields.hasKey("test_dir"))
  if fields.hasKey("test_dir") and common.getStr(copy, "path") != common.getStr(project, "path"):
    rememberTestDirectory(store, common.getStr(copy, "path"))
  if approval != nil and getBool(approval,"independent"):
    if common.getStr(copy,"path") != common.getStr(approval,"isolated_checkout"):
      raise newException(OmniError,"Autorisation de copie indépendante invalide.")
    # Independent model cards reserve one test slot and their exact model
    # grant. Independent ordinary cards retain the original weighted width.
    if approval.hasKey("model_parallelism"):
      if getInt(approval,"model_parallelism") notin 1..configuredModelWidth(project):
        raise newException(OmniError,"Autorisation de capacité modèles indépendante invalide.")
      copy["parallelism"] = %1
    else:
      if getInt(approval,"required_parallelism") notin 1..getInt(project,"parallelism",1):
        raise newException(OmniError,"Autorisation de capacité tests indépendante invalide.")
      copy["parallelism"] = approval["required_parallelism"]
    metadata["independent"] = %true
  copy["card_inputs"] = inputs
  let spec = cardManifest(fields, common.getStr(copy, "path"), name, publish)
  result = createRun(root, store, copy, spec, currentSha(copy), metadata)

proc cardPredecessors*(run: JsonNode): seq[string] =
  if not run.hasKey("card"): return
  let after = common.getStr(run["card"], "after")
  if after.len > 0: result.add after
  if run["card"].hasKey("after_all"):
    for id in strings(run["card"]["after_all"]):
      if id notin result: result.add id

proc cardReady*(store: Store, run: JsonNode): bool =
  for id in cardPredecessors(run):
    if not getBool(getRun(store, id), "complete"): return false
  true

proc setGlobal*(root, variable, value: string) =
  let config = loadConfig(root)
  let key = variable.toLowerAscii.replace('-', '_')
  case key
  of "root", "work_root": config["roots"] = %(@[absolutePath(expandTilde(value)).normalizedPath])
  of "installation", "secrets_file", "keys_file", "key_file":
    config[if key == "installation": key else: "secrets_file"] =
      %(if value == "off" and key != "installation": "" else: absolutePath(expandTilde(value)).normalizedPath)
  of "results_repository", "results_repo":
    validateRepositoryUrl(value)
    config["results_repository"] = %value
    if config.hasKey("card_results"): config.delete("card_results")
  of "results_branch", "card_branch":
    validateBranch(value)
    config[key] = %value
  of "auto_publish": config[key] = %asBool(%value)
  of "max_parallelism", "max_model_parallelism":
    try: config[key] = %parseInt(value)
    except ValueError: raise newException(OmniError, key & " : entier de 1 à 64 attendu.")

  of "resource_limit":
    let pair = value.split('=',1)
    if pair.len != 2 or not validResourceName(pair[0]):
      raise newException(OmniError,"resource_limit : utiliser NOM=1..64 ou NOM=unset.")
    if pair[1] == "unset":
      if config["resource_limits"].hasKey(pair[0]): config["resource_limits"].delete(pair[0])
    else:
      var width: int
      try: width = parseInt(pair[1])
      except ValueError: raise newException(OmniError,"resource_limit : entier de 1 à 64 attendu.")
      if width notin 1..64: raise newException(OmniError,"resource_limit : entier de 1 à 64 attendu.")
      config["resource_limits"][pair[0]] = %width

  of "interval", "scan_seconds":
    try: config["scan_seconds"] = %parseInt(value)
    except ValueError: raise newException(OmniError, "Intervalle entier positif attendu.")
  of "suffix", "suffixes", "add_suffix", "remove_suffix":
    var items = if key in ["add_suffix", "remove_suffix"]: suffixes(config) else: @[]
    for ending in value.toLowerAscii.replace(',', ' ').splitWhitespace:
      if not ending.allCharsInSet(IdentChars + {'-', '.'}) or ending in [".", ".."]:
        raise newException(OmniError, "Suffixe invalide.")
      let index = items.find(ending)
      if key == "remove_suffix":
        if index >= 0: items.delete(index)
      elif index < 0: items.add ending
    if items.len == 0: raise newException(OmniError, "Conserver au moins un suffixe pour init.")
    config["suffixes"] = %items
  else: raise newException(OmniError, "Paramètre inconnu. Voir omnitest --help.")
  saveConfig(root, config)

proc completedForProject*(store: Store, project: JsonNode, number: int): bool =
  if cardCompleted(store, common.getStr(project, "name"), number): return true
  if project.hasKey("index_aliases"):
    for alias in strings(project["index_aliases"]):
      if cardCompleted(store, alias, number): return true

proc configureProject*(root: string, store: Store, project: JsonNode, key, value: string): JsonNode =
  var settings = projectOptions(project)
  if key in ["path", "secrets_section", "proof_depth", "parallelism", "model_parallelism"]:
    let name = common.getStr(project, "name")
    let owner = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
    defer: releaseLock(owner)
    let worker = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
    defer: releaseLock(worker)
    requireIdle(store, project)
    if key == "path":
      relocateProject(store, project, value)
    elif key in ["parallelism","model_parallelism"]:
      if value == "unset":
        if project.hasKey(key): project.delete(key)
      else:
        var width: int
        try: width = parseInt(value)
        except ValueError: raise newException(OmniError, key & " : entier de 1 à 64 attendu.")
        if width notin 1..64: raise newException(OmniError, key & " : entier de 1 à 64 attendu.")
        let capKey = if key == "model_parallelism": "max_model_parallelism" else: "max_parallelism"
        if width > getInt(loadConfig(root),capKey,64):
          raise newException(OmniError,key & " exceeds " & capKey)
        project[key] = %width
      putProject(store, project)
    elif key == "proof_depth":
      case value
      of "unset":
        if project.hasKey(key): project.delete(key)
      of "1", "2", "3": project[key] = %parseInt(value)
      of "max": project[key] = %3
      else: raise newException(OmniError, "Proof depth must be 1, 2, 3, max or unset")
      putProject(store, project)
    else:
      if value == "unset":
        if project.hasKey(key): project.delete(key)
      elif value.len == 0 or value in [".", ".."] or not value.allCharsInSet(IdentChars + {'-', '.'}):
        raise newException(OmniError, "Invalid project secrets section")
      else:
        project[key] = %value
      putProject(store, project)
  elif key.len > 0:
    if key notin ["card", "card_branch", "results_branch", "test_dir", "key_file", "providers",
                  "environment", "command", "version", "timeout_seconds", "stop_on_error"]:
      raise newException(OmniError, "Paramètre de projet inconnu. Voir docs/FICHES.md.")
    if value == "unset":
      if settings.hasKey(key): settings.delete(key)
    elif key == "card":
      let file = localCard(value)
      discard parseCard(readCardFile(file), file.lastPathPart, common.getStr(project, "name"), alias = projectLabel(project))
      settings[key] = %(if value.allCharsInSet(IdentChars + {'-'}): value else: file)
    elif key == "card_branch":
      validateBranch(value)
      settings[key] = %value
    else:
      let item = newJObject()
      item[key] = %value
      settings[key] = parseCard($item, "omnicard", common.getStr(project, "name"), settingOnly = true)[key]
    project["settings"] = settings
    putProject(store, project)
  result = %*{"project": projectLabel(project), "project_id": common.getStr(project, "name"),
    "path": common.getStr(project, "path"), "profile": common.getStr(project, "profile"),
    "secrets_section": credentialSection(project), "proof_depth": proofDepth(project), "settings": settings,
    "parallelism": getInt(project, "parallelism", 1), "max_parallelism": getInt(loadConfig(root), "max_parallelism", 64),
    "model_parallelism": configuredModelWidth(project),
    "model_parallelism_source": (if project.hasKey("model_parallelism"): "explicit" else: "legacy_parallelism"),
    "max_model_parallelism": getInt(loadConfig(root),"max_model_parallelism",10),
    "resource_limits": loadConfig(root)["resource_limits"],
    "suffixes": suffixes(loadConfig(root)), "cards": []}
  let scan = scanCards(root, project, true)
  for card in scan.cards:
    let n = getInt(card.fields, "number")
    let entry = %*{"number": n, "file": card.source["filename"],
      "branch": card.source["branch"], "card_branch": card.source["branch"], "providers": card.fields["providers"],
      "window": window(card.fields), "completed": completedForProject(store, project, n),
      "redo": getBool(card.fields, "redo")}
    if card.fields.hasKey("branch"): entry["test_branch"] = card.fields["branch"]
    if card.fields.hasKey("version"): entry["version"] = card.fields["version"]
    if card.fields.hasKey("recipe"):
      entry["recipe"] = %common.getStr(card.fields, "recipe", "inline")
      entry["approval_required"] = %true
      if card.fields.hasKey("budget_usd"): entry["budget_usd"] = card.fields["budget_usd"]
    result["cards"].add entry
  result["errors"] = %scan.errors
  if scan.cards.len == 0:
    result["hint"] = %"Ajouter les sources et une fiche omnicard.json ou testcard.md à la racine du projet."

type
  ConsentReader* = proc(prompt: string): string {.closure.}
  PlanLauncher* = proc(card: Card, previous: string, consent: ConsentReader): JsonNode {.closure.}

proc submissionUnchanged(before, after: seq[JsonNode]): bool =
  ## Workers in an already admitted cohort may progress while consent waits.
  ## A new submission, changed dependencies or a revived inactive run must
  ## instead invalidate the old batch's scheduling decisions.
  if before.len != after.len: return false
  for i, old in before:
    let current = after[i]
    if common.getStr(old, "id") != common.getStr(current, "id") or
        old{"card"} != current{"card"} or old{"project_record"} != current{"project_record"}:
      return false
    if common.getStr(old, "status") notin ["queued", "running", "prepared"] and
        common.getStr(current, "status") in ["queued", "running", "prepared"]:
      return false
  true

proc independentRecipe(card: Card): bool =
  card.fields{"recipe"} != nil and card.fields["recipe"].kind == JObject and
    getBool(card.fields["recipe"], "independent")

proc queueCards*(root: string, store: Store, project: JsonNode, scan: CardScan,
                 latest, offline, publish: bool, provider: string,
                  launchPlan: PlanLauncher = nil): tuple[runs: seq[JsonNode], started: seq[string], failed: bool] =
  let name = common.getStr(project, "name")
  let label = projectLabel(project)
  for message in scan.errors:
    stderr.writeLine(label & " — " & message)
    result.failed = true
  if scan.cards.len == 0: return
  let ownerPath = root / "locks" / ("project-" & digest(name) & ".lock")
  let workerPath = root / "locks" / ("worker-" & digest(name) & ".lock")
  var lock = acquireLock(ownerPath)
  defer: releaseLock(lock)
  var worker = acquireLock(workerPath)
  defer: releaseLock(worker)
  var staleBatch = false
  let consent: ConsentReader = proc(prompt: string): string =
    # The receipt is already durable. Release both kernel leases *before*
    # displaying the prompt. Never remove lock files or hold test capacity.
    let beforeRuns = listRuns(store, name)
    let beforeProject = getProject(store, name)
    let beforeConfig = loadConfig(root)
    staleBatch = true
    releaseLock(worker)
    worker = -1
    releaseLock(lock)
    lock = -1
    stderr.write(prompt)
    stderr.flushFile()
    var answer: string
    if not stdin.readLine(answer): answer = ""
    # Only continue the same batch if its scheduling assumptions are intact.
    # On a failed reacquisition the catch below stops the entire stale batch.
    lock = acquireLock(ownerPath)
    worker = acquireLock(workerPath)
    if getProject(store, name) != beforeProject or loadConfig(root) != beforeConfig or
        not submissionUnchanged(beforeRuns, listRuns(store, name)):
      raise newException(OmniError, "La file ou la configuration a changé pendant l’attente. " &
        "Consultez omnitest config et reprenez le plan explicitement.")
    let current = scanCards(root, project, offline = offline, fetch = false)
    if current.errors != scan.errors or current.cards.len != scan.cards.len:
      raise newException(OmniError, "Les fiches ont changé pendant l’attente. Préparer ou reprendre explicitement.")
    for i, old in scan.cards:
      if old.fields != current.cards[i].fields:
        raise newException(OmniError, "Les fiches ont changé pendant l’attente. Préparer ou reprendre explicitement.")
    staleBatch = false
    return answer
  let existing = listRuns(store, name)
  var activeNumbers: seq[int]
  var activeCohort: seq[string]
  for run in existing:
    if not getBool(run, "complete") and common.getStr(run, "status") in ["queued", "running"]:
      let id = common.getStr(run, "id")
      if not run.hasKey("card") or not getBool(run["card"], "independent") or
          not run.hasKey("project_record") or campaignLockKey(run["project_record"]) == name or
          not cardReady(store, run) or not identityAlive(common.getStr(run, "controller_identity")) or
          fileExists(root / "runs" / id / "stop.request"):
        raise newException(OmniError, "File déjà active. Consulter omnitest ps ou utiliser resume.")
      activeNumbers.add getInt(run["card"], "number")
      activeCohort.add id
  if activeCohort.len > 0:
    # Do not bypass an ordinary barrier, interrupted resumable plan or native
    # request. Only an already-running isolated cohort accepts a new member.
    for run in existing:
      if common.getStr(run, "id") in activeCohort: continue
      if not getBool(run, "execution_complete") and
          (not getBool(run, "complete") or run.hasKey("native") or
           (run.hasKey("card") and run["card"].hasKey("plan_sha256"))):
        raise newException(OmniError, "Une campagne est en cours ou à reprendre. Consulter omnitest status.")
  var eligible: seq[Card]
  for card in scan.cards:
    let n = getInt(card.fields, "number")
    if window(card.fields) != "ready": continue
    if n in activeNumbers: continue
    if not getBool(card.fields, "redo") and completedForProject(store, project, n): continue
    eligible.add card
  if eligible.len == 0: return
  discard tmuxVersion()
  if latest: eligible = @[eligible[^1]]
  if activeCohort.len > 0:
    for card in eligible:
      if not independentRecipe(card) or getInt(card.fields, "number") <= max(activeNumbers):
        raise newException(OmniError, "File indépendante active : seules les nouvelles fiches indépendantes suivantes sont admissibles. Consulter omnitest ps.")
  # The scan already fetched refs. Keep the existing campaign guards, but
  # leave all branch updates to discover and update.
  if launchPlan != nil and not offline and canUpdate(project):
    for card in eligible:
      if not card.fields.hasKey("recipe") or card.fields.hasKey("branch"): continue
      if activeCohort.len == 0: requireIdle(store, project)
      protectCheckout(root, project)
      break
  # Ordinary cards remain FIFO. Consecutive explicitly independent plans
  # share a barrier; the following ordinary card waits for the entire cohort.
  var barrier: seq[string]
  var cohort = activeCohort
  for card in eligible:
    try:
      let independent = independentRecipe(card)
      let deps = if not independent and cohort.len > 0: cohort else: barrier
      let previous = if deps.len == 1: deps[0] else: ""
      var run: JsonNode
      if card.fields.hasKey("recipe"):
        if launchPlan == nil or offline or provider.len > 0:
          raise newException(OmniError, "Confirmation interactive requise. Utilisez omnitest run " & label & " dans un terminal.")
        run = launchPlan(card, previous, consent)
      else:
        run = prepareCard(root, store, project, card, previous, provider, offline, publish)
      if deps.len > 1:
        run["card"]["after_all"] = %deps
        putRun(store,run)
      result.runs.add run
      let id = common.getStr(run, "id")
      if independent and getBool(run["card"],"independent"):
        cohort.add id
        # The plan is approved, durably queued, and has its own checkout lock.
        # The registration submission lock fences other dispatchers until this
        # batch finishes. Do not reacquire that lock through dispatchRun or
        # start a card whose preceding FIFO barrier is still incomplete.
        if cardReady(store, run) and campaignLockKey(run["project_record"]) != name:
          try:
            discard startDetached(root, id)
            result.started.add id
            stderr.writeLine(label & " — fiche " & $getInt(card.fields, "number") &
              " — soumise (" & id & ").")
          except CatchableError:
            # Keep the durable submission; the normal post-batch dispatch or
            # explicit recovery can retry it without another approval.
            stderr.writeLine(label & " — fiche " & $getInt(card.fields, "number") &
              " — soumise, démarrage différé (" & id & ").")
      else:
        barrier = @[id]
        cohort.setLen(0)
    except CatchableError as error:
      result.failed = true
      stderr.writeLine(label & " — fiche " & $getInt(card.fields, "number") & " — " & error.msg)
      if staleBatch: break
