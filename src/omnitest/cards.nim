## Discover contracts without checking out their branches. Each numbered
## execution is translated to a normal v1 campaign, using the existing worker,
## locks, journal, reporting and recovery machinery.
import std/[json, os, strutils, algorithm, tables]
import ./[common, projects, storage, cardspec, cardkeys, manifest, runtime, github]
import ./backends/tmux
import ./updates, ./selfupdate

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
  if sync and fetch: updateRefs(project, false)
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

proc resolveVersion(project: JsonNode, fields: JsonNode, offline: bool): string =
  let version = common.getStr(fields, "version")
  let target = common.getStr(fields, "branch")
  let path = common.getStr(project, "path")
  if getBool(project, "local") or (project.hasKey("availability") and
      common.getStr(project["availability"], "status") == "unborn"):
    if version.len > 0 or target.len > 0: raise newException(OmniError, "Version demandée sans historique Git. Créer un premier commit.")
    return ""
  let branch = common.getStr(project, "branch")
  let refname = if target.len > 0: target elif version.len > 0: version else: branch
  if refname.startsWith("-") or refname.contains(':'):
    raise newException(OmniError, "Référence Git invalide.")
  var refs: seq[string]
  let remote = common.getStr(project, "remote")
  if not offline and refname.len > 0 and (isGithub(remote) or localRemote(remote)):
    refs.add "refs/remotes/origin/" & refname
  if target.len > 0:
    # Never resolve a tag, a revision expression or HEAD for a branch request.
    refs.add "refs/heads/" & target
    if offline: refs.add "refs/remotes/origin/" & target
  else:
    refs.add(if version.len > 0: version else: "HEAD")
    if version.len > 0: refs.add "refs/remotes/origin/" & version
  for reference in refs:
    let resolved = git(@["rev-parse", "--verify", "--quiet", "--end-of-options", reference & "^{commit}"], path)
    if resolved.code == 0:
      result = resolved.output.strip
      if version.len == 0 and target.len == 0 and reference != "HEAD" and
          git(@["merge-base", "--is-ancestor", "HEAD", result], path).code != 0:
        if git(@["merge-base", "--is-ancestor", result, "HEAD"], path).code == 0: return currentSha(project)
        raise newException(OmniError, "Historique divergent. Préciser version ou utiliser --offline.")
      return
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
               fromBranch: bool): JsonNode =
  let source = common.getStr(project, "path")
  let name = common.getStr(project, "name")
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

proc planCheckout*(root: string, project, binding: JsonNode, expected = ""): JsonNode =
  ## The card stays in the registered repository. Only the runner and sources
  ## come from the requested branch. Recheck the exact commit before approval.
  if binding == nil or not binding.hasKey("branch"): return project
  let sha = resolveVersion(project, binding, false)
  let session = "plan-" & $getInt(binding, "number") & "-" & sha
  let installation = common.getStr(loadConfig(root), "installation", installationRoot())
  if expected.len > 0 and (sha != expected or not dirExists(safePath(installation,
      "projects" / common.getStr(project, "name") / session / ".git"))):
    raise newException(OmniError, "La branche ou le dossier du plan a changé. Préparer un nouveau plan.")
  workspace(project, binding, sha, installation, session, true)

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
    if fields.hasKey("api_key"):
      inputs["inline"] = card.source
      inputs["inline"]["project_label"] = %projectLabel(project)
    chooseKeys(inputs, name, alternative)
  if fields.hasKey("branch"): metadata["test_branch"] = fields["branch"]
  if approval != nil and approval.hasKey("test_branch"): metadata["test_branch"] = approval["test_branch"]
  let sha = resolveVersion(project, fields, offline or approval != nil)
  let copy = workspace(project, fields, sha, common.getStr(config, "installation", installationRoot()),
                       session, fromBranch and card.fields.hasKey("test_dir"))
  if fields.hasKey("test_dir") and common.getStr(copy, "path") != common.getStr(project, "path"):
    rememberTestDirectory(store, common.getStr(copy, "path"))
  copy["card_inputs"] = inputs
  let spec = cardManifest(fields, common.getStr(copy, "path"), name, publish)
  result = createRun(root, store, copy, spec, currentSha(copy), metadata)

proc cardReady*(store: Store, run: JsonNode): bool =
  if not run.hasKey("card"): return true
  let after = common.getStr(run["card"], "after")
  if after.len == 0: return true
  getBool(getRun(store, after), "complete")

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
  if key.len > 0:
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
  result = %*{"project": projectLabel(project), "path": common.getStr(project, "path"),
    "settings": settings, "suffixes": suffixes(loadConfig(root)), "cards": []}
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

type PlanLauncher* = proc(card: Card, previous: string): JsonNode {.closure.}

proc queueCards*(root: string, store: Store, project: JsonNode, scan: CardScan,
                 latest, offline, publish: bool, provider: string,
                 launchPlan: PlanLauncher = nil): tuple[runs: seq[JsonNode], failed: bool] =
  let name = common.getStr(project, "name")
  for message in scan.errors:
    stderr.writeLine(name & " — " & message)
    result.failed = true
  if scan.cards.len == 0: return
  let lock = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
  defer: releaseLock(lock)
  let worker = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
  defer: releaseLock(worker)
  for run in listRuns(store, name):
    if not getBool(run, "complete") and common.getStr(run, "status") in ["queued", "running"]:
      raise newException(OmniError, "File déjà active. Consulter omnitest ps ou utiliser resume.")
  var eligible: seq[Card]
  for card in scan.cards:
    let n = getInt(card.fields, "number")
    if window(card.fields) != "ready": continue
    if not getBool(card.fields, "redo") and completedForProject(store, project, n): continue
    eligible.add card
  if eligible.len == 0: return
  discard tmuxVersion()
  if latest: eligible = @[eligible[^1]]
  # Synchronize once, before making any run durable. No automatic checkout
  # changes for ordinary cards, offline mode, or unattended batches.
  if launchPlan != nil and not offline and canUpdate(project):
    for card in eligible:
      if not card.fields.hasKey("recipe") or card.fields.hasKey("branch"): continue
      requireIdle(store, project)
      protectCheckout(root, project)
      discard advanceBranch(project)
      project["availability"] = projectAvailability(project)
      putProject(store, project)
      break
  var previous = ""
  for card in eligible:
    try:
      var run: JsonNode
      if card.fields.hasKey("recipe"):
        if launchPlan == nil or offline or provider.len > 0:
          raise newException(OmniError, "Confirmation interactive requise. Utilisez omnitest run " & name & " dans un terminal.")
        run = launchPlan(card, previous)
      else:
        run = prepareCard(root, store, project, card, previous, provider, offline, publish)
      result.runs.add run
      previous = common.getStr(run, "id")
    except CatchableError as error:
      result.failed = true
      stderr.writeLine(name & " — fiche " & $getInt(card.fields, "number") & " — " & error.msg)
