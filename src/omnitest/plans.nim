## Two-phase cards. A recipe can prepare a local plan but cannot authorize it.
## The project owns the evidence, its live accounting and credential reader.
import std/[json, os, strutils, algorithm]

const FrozenRecipeKit = staticRead("adapters/recipe_kit.py")
const RecipeKitFile = "omnitest-recipe-kit.py"
const LegacyApprovalLock = staticRead("adapters/legacy_approval_lock.py")
import ./[common, cards, cardspec, campaign_protocol, storage, projects, selfupdate]
import ./updates, ./capacity
import ./backends/tmux

proc refuse(message: string) {.noreturn.} =
  raise newException(OmniError, message)

proc requireClean(root: string, project: JsonNode): string =
  let path = common.getStr(project, "path")
  if getBool(project, "local") or not (dirExists(path / ".git") or fileExists(path / ".git")):
    refuse("Un plan exige un dépôt Git avec une révision validée.")
  protectCheckout(root, project)
  if gitChecked(@["status", "--porcelain", "--untracked-files=normal"], path).len > 0:
    refuse("Le dépôt doit être propre. Placez les fiches locales hors du dépôt.")
  currentSha(project)

proc program(path, script: string): seq[string] =
  if script.len == 0: refuse("Indiquez le chemin du programme dans le champ runner.")
  let full = safePath(path, script)
  if not fileExists(full) or script.startsWith("-") or
      git(@["--literal-pathspecs", "ls-files", "--error-unmatch", "--", script], path).code != 0:
    refuse("Programme de campagne absent ou non suivi par Git. Vérifiez la recette et la révision.")
  if script.endsWith(".py"): @["python3", script] else: @["./" & script]

proc usdMicros(value: string): int =
  let parts = value.split('.')
  if parts.len notin [1, 2] or parts[0].len notin 1..12 or not parts[0].allCharsInSet(Digits) or
      (parts.len == 2 and (parts[1].len notin 1..6 or not parts[1].allCharsInSet(Digits))):
    refuse("Budget USD invalide. Utilisez un montant positif avec six décimales au maximum.")
  result = parseInt(parts[0]) * 1_000_000
  if parts.len == 2: result += parseInt(alignLeft(parts[1], 6, '0'))
  if result <= 0: refuse("Le budget doit être strictement positif.")

proc parameters(recipe: JsonNode, budget: string): seq[string] =
  if recipe.kind != JObject: refuse("Recette JSON attendue.")
  for key, value in recipe:
    case key
    of "runner", "generator":
      if value.kind != JString or value.getStr.len == 0: refuse("Chemin de programme attendu.")
    of "budget_required", "key_file", "resumable", "independent", "recipe_kit":
      if value.kind != JBool: refuse("Les indicateurs de la recette doivent être des booléens.")
    of "providers", "settings_args":
      if value.kind != JArray: refuse("Liste de textes attendue.")
      discard strings(value)
    of "parameters":
      if value.kind != JObject: refuse("parameters doit être un objet.")
    of "required_parallelism", "required_model_parallelism":
      if value.kind != JInt or value.getBiggestInt notin 1..64:
        refuse(key & " : entier de 1 à 64 attendu.")
    else: refuse("Champ de recette inconnu. Consulter docs/FICHES.md.")
  if recipe.hasKey("required_parallelism") and recipe.hasKey("required_model_parallelism"):
    refuse("Choisissez required_model_parallelism ou required_parallelism, pas les deux.")
  if getBool(recipe,"independent") and not (recipe.hasKey("required_parallelism") or
      recipe.hasKey("required_model_parallelism")):
    refuse("independent exige required_parallelism ou required_model_parallelism pour réserver une largeur exacte.")
  if recipe.hasKey("settings_args") and not recipe.hasKey("generator"):
    refuse("settings_args nécessite un générateur de fiche.")
  if getBool(recipe, "budget_required") and budget.len == 0:
    refuse("Précisez le plafond avec --budget-usd MONTANT. La préparation ne vaut pas autorisation.")
  if budget.len > 0:
    discard usdMicros(budget)
    result.add @["--budget-usd", budget]
  if not recipe.hasKey("parameters"): return
  for key, value in recipe["parameters"]:
    if key.len == 0 or key[0] notin Letters or not key.allCharsInSet(IdentChars + {'-'}) or
        key in ["live", "prepare", "output", "number", "budget-usd", "key-file", "authorize-plan",
                "api-key", "api_key", "password", "token", "secret"]:
      refuse("Paramètre réservé ou invalide dans la recette.")
    result.add "--" & key
    let values = case value.kind
      of JInt: @[$value]
      of JString: @[value.getStr]
      of JArray: strings(value)
      else: newSeq[string]()
    if values.len == 0: refuse("Précisez un entier, un texte ou une liste de textes.")
    for item in values:
      if item.len == 0 or item.startsWith("-") or '\0' in item:
        refuse("Valeur de paramètre vide ou assimilable à une option.")
      result.add item

proc requireRecipeCapacity(root: string, project, recipe: JsonNode) =
  # Validate again for persisted prepared plans, before approval.
  for key in ["required_parallelism","required_model_parallelism"]:
    if recipe.hasKey(key) and (recipe[key].kind != JInt or recipe[key].getBiggestInt notin 1..64):
      refuse(key & " : entier de 1 à 64 attendu.")
  if recipe.hasKey("required_parallelism") and recipe.hasKey("required_model_parallelism"):
    refuse("Choisissez required_model_parallelism ou required_parallelism, pas les deux.")
  if getBool(recipe,"independent") and not (recipe.hasKey("required_parallelism") or
      recipe.hasKey("required_model_parallelism")):
    refuse("independent exige required_parallelism ou required_model_parallelism pour réserver une largeur exacte.")
  let config = loadConfig(root)
  if modelRecipe(recipe):
    let required = recipeModelWidth(project,recipe)
    let width = configuredModelWidth(project)
    let cap = getInt(config,"max_model_parallelism",10)
    if required notin 1..64 or required > width or required > cap:
      refuse("Capacité modèles insuffisante : recette exige " & $required &
        ", projet configuré à " & $width & ", plafond global " & $cap &
        ". Ajustez omnitest config " & projectLabel(project) &
        " model_parallelism et, si nécessaire, omnitest set max_model_parallelism. Aucun lancement.")
  else:
    let width = getInt(project,"parallelism",1)
    let cap = getInt(config,"max_parallelism",64)
    let required = getInt(recipe,"required_parallelism",1)
    let grant = if getBool(recipe,"independent"): required else: width
    if required > width or grant > cap:
      refuse("Capacité tests insuffisante : recette exige " & $required &
        ", projet configuré à " & $width & ", plafond global " & $cap &
        ". Ajustez omnitest config " & projectLabel(project) &
        " parallelism et, si nécessaire, omnitest set max_parallelism. Aucun lancement.")

proc planBase(root, name: string): string =
  safePath(expandFilename(root), "plans" / name)

proc receipts(root, name: string): seq[JsonNode] =
  let base = planBase(root, name)
  if not dirExists(base): return
  for kind, leaf in walkDir(base, relative = true, checkDir = true):
    if kind != pcDir or not leaf.allCharsInSet(Digits): continue
    let file = safePath(base, leaf / "receipt.json")
    if not fileExists(file): continue
    let record = readProtocolJson(file)
    let subdir = common.getStr(record, "output_directory", "output")
    if common.getStr(record, "project") != name or $getInt(record, "number") != leaf or
        not (subdir == "output" or (subdir.startsWith("output-") and subdir.allCharsInSet(IdentChars + {'-'}))) or
        common.getStr(record, "output") != safePath(base, leaf / subdir) or
        not validHex(common.getStr(record, "plan_sha256"), 64) or
        not record.hasKey("recipe") or record["recipe"].kind != JObject:
      refuse("Enregistrement de plan invalide. Conservez les preuves et vérifiez le dossier plans.")
    result.add record
  result.sort(proc(a, b: JsonNode): int = cmp(getInt(a, "number"), getInt(b, "number")))

proc cancellationPath(record: JsonNode): string =
  let output = common.getStr(record, "output")
  safePath(parentDir(output), output.lastPathPart & "-cancelled.json")

proc cancellation(record: JsonNode): JsonNode =
  let path = cancellationPath(record)
  if symlinkExists(path) or dirExists(path):
    refuse("Marqueur d’annulation invalide. Conservez les preuves.")
  if not fileExists(path): return nil
  result = readProtocolJson(path)
  for key in ["project", "number", "plan_sha256", "output"]:
    if result{key} != record{key}:
      refuse("Marqueur d’annulation incompatible avec le plan préparé.")
  if common.getStr(result, "cancelled_at").len == 0:
    refuse("Marqueur d’annulation incomplet.")

proc summary(record: JsonNode): JsonNode =
  result = newJObject()
  for key in ["project", "number", "source_sha", "plan_sha256", "output",
              "budget_usd", "jobs", "max_posts", "key_file", "source_ref", "test_branch"]:
    if record.hasKey(key): result[key] = record[key]
  result["test_dir"] = record["path"]
  result["recipe"] = record["recipe"]

proc listPlans*(root: string, store: Store, name: string): JsonNode =
  result = newJArray()
  let records = receipts(root, name)
  if records.len == 0: return
  let runs = listRuns(store, name)
  for record in records:
    let item = summary(record)
    let cancelled = cancellation(record)
    item["status"] = %(if cancelled == nil: "awaiting_approval" else: "cancelled")
    if cancelled != nil: item["cancelled_at"] = cancelled["cancelled_at"]
    for run in runs:
      if run.hasKey("card") and common.getStr(run["card"], "plan_sha256") == common.getStr(record, "plan_sha256"):
        item["status"] = run["status"]
        item["run_id"] = run["id"]
        break
    result.add item

proc verify(record: JsonNode) =
  let file = safePath(common.getStr(record, "output"), "plan.json")
  if canonicalPlanHash(file) != common.getStr(record, "plan_sha256"):
    refuse("Le plan a changé. L’empreinte approuvée ne correspond plus.")
  let plan = readProtocolJson(file)
  if getBool(record["recipe"], "recipe_kit"):
    let kit = safePath(common.getStr(record, "output"), RecipeKitFile)
    if not fileExists(kit) or symlinkExists(kit):
      refuse("Kit de recette figé absent.")
    let checked = runCmd(@["sha256sum", "--", kit], env = nativeProtocolEnvironment(), timeoutSec = 15)
    let parts = checked.output.splitWhitespace
    if checked.code != 0 or parts.len == 0 or not validHex(parts[0], 64) or
        parts[0] != common.getStr(plan, "recipe_kit_sha256"):
      refuse("Le kit de recette ne correspond plus au plan.")
  let budget = common.getStr(record, "budget_usd")
  let sha = common.getStr(record, "source_sha")
  if not (plan.hasKey("source_sha") or plan.hasKey("sdk_sha")) or
      (plan.hasKey("source_sha") and common.getStr(plan, "source_sha") != sha) or
      (plan.hasKey("sdk_sha") and common.getStr(plan, "sdk_sha") != sha):
    refuse("Le plan ne correspond pas à la révision Git.")
  if (budget.len > 0 and getInt(plan, "budget_usd_micros") != usdMicros(budget)) or
      (budget.len == 0 and plan.hasKey("budget_usd_micros")):
    refuse("Le plafond du plan ne correspond pas à --budget-usd.")

proc occupied(root: string, store: Store, project: JsonNode, binding: JsonNode,
              inBatch: bool): seq[int] =
  let scan = scanCards(root, project, offline = binding == nil, fetch = false)
  var found = false
  if binding == nil and scan.errors.len > 0:
    refuse("Fiches locales ambiguës ou invalides. Vérifiez omnitest config.")
  for card in scan.cards:
    if binding != nil and card.fields == binding and window(card.fields) == "ready":
      found = true
    else:
      result.add getInt(card.fields, "number")
  if binding != nil and not found:
    refuse("La fiche a changé, a expiré ou est absente. Aucun lancement.")
  for run in listRuns(store, common.getStr(project, "name")):
    if not inBatch and not getBool(run, "complete") and common.getStr(run, "status") in ["queued", "running", "prepared", "paused"]:
      refuse("Une campagne est active. Consulter omnitest ps.")
    if run.hasKey("card"): result.add getInt(run["card"], "number")

template withProjectLocks(root, name: string, body: untyped) =
  let owner = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
  defer: releaseLock(owner)
  let worker = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
  defer: releaseLock(worker)
  body

proc prepareLocked(root: string, store: Store, project: JsonNode,
                   recipePath, budget, keyFile, number: string,
                   binding: JsonNode = nil): JsonNode =
  let name = common.getStr(project, "name")
  let checkout = planCheckout(root, project, binding)
  let reference = common.getStr(checkout, "plan_ref")
  if reference.len > 0:
    let source = if reference.startsWith("refs/remotes/"): reference["refs/remotes/".len .. ^1]
      elif reference.startsWith("refs/heads/"): branchName(reference)
      elif reference.startsWith("refs/omnitest/tags/"): "tag " & reference["refs/omnitest/tags/".len .. ^1]
      else: reference
    stderr.writeLine("Copie isolée de " & source & ". Le dossier de travail reste intact.")
  let path = common.getStr(checkout, "path")
  let sha = requireClean(root, checkout)
  var recipe: JsonNode
  if binding != nil and binding["recipe"].kind == JObject:
    recipe = binding["recipe"]
  else:
    let file = if recipePath.len == 0: path / ".omnitest-plan.json"
      elif recipePath.allCharsInSet(IdentChars + {'-'}):
        sourceRoot() / "examples" / (recipePath & ".plan.json")
      else: absolutePath(expandTilde(recipePath))
    if not fileExists(file): refuse("Recette absente. Indiquez --recipe FICHIER ou ajoutez .omnitest-plan.json au projet.")
    if recipePath.len == 0 and git(@["ls-files", "--error-unmatch", "--", ".omnitest-plan.json"], path).code != 0:
      refuse("Versionnez .omnitest-plan.json ou sélectionnez explicitement une recette avec --recipe.")
    try: recipe = parseJson(readCardFile(file))
    except CatchableError: refuse("Recette JSON illisible ou invalide.")
  let args = parameters(recipe, budget)
  if getBool(recipe,"independent") and (binding == nil or reference.len == 0 or
      path == common.getStr(project,"path")):
    refuse("Une recette indépendante exige une fiche et sa copie Git isolée.")
  requireRecipeCapacity(root, project, recipe)
  let runner = program(path, common.getStr(recipe, "runner"))
  if recipe.hasKey("generator"): discard program(path, common.getStr(recipe, "generator"))
  var key = ""
  if getBool(recipe, "key_file"):
    let configured = if keyFile.len > 0: keyFile
      else: setting(project, "key_file", common.getStr(loadConfig(root), "secrets_file"))
    if configured.len == 0: refuse("Cette recette nécessite un chemin --key-file.")
    key = absolutePath(expandTilde(configured), if keyFile.len > 0: getCurrentDir() else: common.getStr(project, "path")).normalizedPath
  elif keyFile.len > 0: refuse("La recette n’a pas demandé de fichier de clés.")
  var used = occupied(root, store, project, binding, binding != nil)
  var n = 0
  if number.len > 0:
    if not number.allCharsInSet(Digits) or number.len > 9 or parseInt(number) < 1:
      refuse("Numéro de fiche attendu entre 1 et 999999999.")
    n = parseInt(number)
  if binding != nil and n in used:
    refuse("Cette fiche a déjà été soumise. Consultez omnitest status avant toute reprise.")
  for old in receipts(root, name):
    let sameCard = if binding == nil: not old.hasKey("card_fields")
      else: old.hasKey("card_fields") and old["card_fields"] == binding
    if cancellation(old) == nil and sameCard and old["recipe"] == recipe and common.getStr(old, "path") == path and
        common.getStr(old, "source_ref") == reference and
        common.getStr(old, "source_sha") == sha and common.getStr(old, "budget_usd") == budget and
        common.getStr(old, "key_file") == key and (n == 0 or n == getInt(old, "number")):
      verify(old)
      return summary(old)
    # A declined draft never owns an execution. A changed card or checkout
    # can replace it, leaving the old output in place for inspection.
    if binding != nil and n == getInt(old, "number") and old.hasKey("card_fields"): continue
    used.add getInt(old, "number")
  let base = planBase(root, name)
  if n == 0:
    if used.len > 0 and max(used) >= 999999999: refuse("Choisissez un numéro libre avec --number.")
    n = if used.len > 0: max(used) + 1 else: 1
    # Never overwrite a partially prepared folder after a failed attempt.
    while dirExists(safePath(base, $n)):
      if n >= 999999999: refuse("Choisissez un numéro libre avec --number.")
      inc n
  if n in used: refuse("Numéro de fiche déjà réservé. Choisissez un autre --number.")
  if base == path or base.startsWith(path & DirSep):
    refuse("OMNITEST_HOME doit être hors du dépôt.")
  let folder = safePath(base, $n)
  if dirExists(folder) and binding == nil:
    refuse("Préparation incomplète conservée dans " & folder & ". Inspectez-la puis choisissez un autre --number.")
  let subdir = if dirExists(folder): newId("output") else: "output"
  let output = safePath(folder, subdir)
  createDir(folder)
  setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})
  createDir(output)
  setFilePermissions(output, {fpUserRead, fpUserWrite, fpUserExec})
  if getBool(recipe, "recipe_kit"):
    writePrivateText(output / RecipeKitFile, FrozenRecipeKit)
  let prepared = runCmd(runner & @["--prepare", "--output", output] & args,
    path, nativeProtocolEnvironment(), 900)
  if prepared.code != 0:
    # No run exists yet. Preserve the bounded capture next to the unique
    # attempt directory (not in runner-owned output or public reports).
    # Never echo arbitrary subprocess output, even during preparation.
    let log = safePath(folder, subdir & "-preparation.log")
    writePrivateText(log, prepared.output)
    let diagnostic = runnerDiagnosticFromTail(prepared.output)
    var receipt = %*{"status": "blocked", "stage": "preparation", "exit_code": prepared.code}
    if diagnostic.hasKey("code"):
      receipt["runner_diagnostics"] = diagnostic
    writeJson(safePath(folder, subdir & "-preparation.json"), receipt)
    let detail = if diagnostic.hasKey("code"): " Diagnostic déclaré : " & common.getStr(diagnostic, "code") & "." else: ""
    refuse("Échec de préparation (code " & $prepared.code & ")." & detail &
      " Journal privé : " & log & ". Diagnostics du projet : " & output)
  if requireClean(root, checkout) != sha: refuse("La révision a changé pendant la préparation.")
  let planFile = safePath(output, "plan.json")
  if not fileExists(planFile): refuse("Le programme n’a pas produit de plan.json dans " & output)
  let plan = readProtocolJson(planFile)
  let fingerprint = canonicalPlanHash(planFile)
  for old in receipts(root, name):
    if common.getStr(old, "plan_sha256") == fingerprint and getInt(old, "number") != n:
      refuse("Plan déjà enregistré. Conservez son dossier d’origine.")
  let record = %*{"project": name, "number": n, "path": path, "source_sha": sha,
    "output": output, "plan_sha256": fingerprint, "recipe": recipe}
  if subdir != "output": record["output_directory"] = %subdir
  if binding != nil: record["card_fields"] = binding
  if reference.len > 0:
    record["source_ref"] = %reference
    let branch = branchName(reference)
    if branch.len > 0: record["test_branch"] = %branch
  if budget.len > 0: record["budget_usd"] = %budget
  if key.len > 0: record["key_file"] = %key
  if plan.hasKey("jobs") and plan["jobs"].kind == JArray: record["jobs"] = %plan["jobs"].len
  if plan.hasKey("max_posts"): record["max_posts"] = %getInt(plan, "max_posts")
  verify(record)
  writeJson(folder / "receipt.json", record)
  return summary(record)

proc preparePlan*(root: string, store: Store, project: JsonNode,
                  recipePath, budget, keyFile, number: string): JsonNode =
  let name = common.getStr(project, "name")
  withProjectLocks(root, name):
    return prepareLocked(root, store, project, recipePath, budget, keyFile, number)

proc optionMap(args: seq[string]): JsonNode =
  ## Compare argument groups regardless of option order. Repeated switches,
  ## positional arguments and extra values must never override a limit.
  result = newJObject()
  var name = ""
  for arg in args:
    if arg.startsWith("-"):
      if not arg.startsWith("--") or '=' in arg or result.hasKey(arg):
        refuse("Option ambiguë ou répétée dans la fiche générée.")
      name = arg
      result[name] = newJArray()
    elif name.len == 0:
      refuse("Argument sans option dans la fiche générée.")
    else:
      result[name].add(%arg)
  if result.hasKey("--budget-usd"):
    let values = strings(result["--budget-usd"])
    if values.len != 1: refuse("Plafond de la fiche générée ambigu.")
    result["--budget-usd"] = %usdMicros(values[0])

proc generatedCard(record: JsonNode): Card =
  let recipe = record["recipe"]
  let path = common.getStr(record, "path")
  let output = common.getStr(record, "output")
  let expected = common.getStr(record, "plan_sha256")
  let number = getInt(record, "number")
  let sha = common.getStr(record, "source_sha")
  let budget = common.getStr(record, "budget_usd")
  let params = parameters(recipe, budget)
  let runner = program(path, common.getStr(recipe, "runner"))
  let key = common.getStr(record, "key_file")
  if getBool(recipe, "key_file") and (not fileExists(key) or getFileSize(key) == 0):
    refuse("Fichier de clés absent ou vide. Vérifiez le chemin dans omnitest config avant de réessayer.")
  let keyArgs = if key.len > 0: @["--key-file", key] else: @[]
  let providers = strings(recipe{"providers"})
  let required = @["--output", output, "--authorize-plan", expected] & keyArgs
  var fields: JsonNode
  if recipe.hasKey("generator"):
    let generator = program(path, common.getStr(recipe, "generator"))
    let generated = runCmd(generator & required & @["--number", $number], path, nativeProtocolEnvironment(), 60)
    if generated.code != 0:
      refuse("Le générateur a refusé le plan. Vérifiez les preuves et le programme préparé.")
    try:
      fields = parseCard(generated.output, "omnicard.json", common.getStr(record, "project"))
    except CatchableError:
      refuse("La fiche produite par le générateur est invalide.")
    for name in fields.keys:
      if name notin ["number", "version", "test_dir", "environment", "providers", "commands",
                     "timeout_seconds", "stop_on_error", "redo"]:
        refuse("Champ interdit sur une fiche générée.")
    if getInt(fields, "number") != number or common.getStr(fields, "version") != sha or
        not getBool(fields, "test_dir") or getBool(fields, "redo") or
        common.getStr(fields, "environment") != "system" or strings(fields["providers"]) != providers or
        not fields.hasKey("commands") or fields["commands"].len != 1:
      refuse("Fiche générée incompatible avec le projet, le numéro ou la révision approuvés.")
    let command = strings(fields["commands"][0])
    let prefix = runner & @["--live"]
    if command.len < prefix.len or command[0..<prefix.len] != prefix:
      refuse("Le programme généré diffère du programme préparé.")
    var expectedArgs = required & params
    if recipe.hasKey("settings_args"):
      let plan = readProtocolJson(safePath(output, "plan.json"))
      for name in strings(recipe["settings_args"]):
        let value = plan{"settings", name.replace('-', '_')}
        if value == nil: refuse("Paramètre du plan absent pour la fiche générée.")
        var extras = newJObject()
        extras[name] = value
        expectedArgs.add parameters(%*{"parameters": extras}, "")
    if optionMap(command[prefix.len..^1]) != optionMap(expectedArgs):
      refuse("Les paramètres, limites ou références de la fiche générée diffèrent du plan.")
  else:
    let command = runner & @["--live"] & required & params
    fields = %*{"number": number, "version": sha, "test_dir": true, "environment": "system",
      "providers": providers, "commands": [command], "timeout_seconds": 3600}
  result = Card(fields: fields, source: %*{"directory": path, "branch": ""})

proc approveLocked(root: string, store: Store, project: JsonNode, fingerprint: string,
                   publish: bool, previous = "", reviewed: JsonNode = nil, prepared: JsonNode = nil): JsonNode =
  if not validHex(fingerprint, 64):
    refuse("L’approbation exige les 64 caractères de l’empreinte SHA-256.")
  let name = common.getStr(project, "name")
  var selected: JsonNode
  for record in receipts(root, name):
    if common.getStr(record, "plan_sha256") == fingerprint.toLowerAscii:
      if selected != nil: refuse("Plusieurs dossiers correspondent au même plan. Lancement refusé.")
      selected = record
  if selected == nil: refuse("Aucun plan préparé avec cette empreinte pour ce projet.")
  if cancellation(selected) != nil:
    refuse("Ce plan a été annulé avant autorisation. Préparez une nouvelle tentative.")
  requireRecipeCapacity(root, project, selected["recipe"])
  let sha = common.getStr(selected, "source_sha")
  let reference = common.getStr(selected, "source_ref")
  let checkout = planCheckout(root, project, selected{"card_fields"}, sha, reference)
  if common.getStr(checkout, "path") != common.getStr(selected, "path") or requireClean(root, checkout) != sha:
    refuse("Le dépôt ou la révision diffère du plan préparé.")
  let n = getInt(selected, "number")
  for run in listRuns(store, name):
    if run.hasKey("card") and common.getStr(run["card"], "plan_sha256") == fingerprint.toLowerAscii:
      refuse("Plan déjà soumis. Consultez omnitest status " & common.getStr(run, "id") & ".")
  if reviewed != nil and (not selected.hasKey("card_fields") or selected["card_fields"] != reviewed or
      summary(selected) != prepared):
    refuse("Le plan ne correspond plus à la fiche examinée.")
  if n in occupied(root, store, project, selected{"card_fields"}, reviewed != nil) or completedForProject(store, project, n):
    refuse("Le numéro de la fiche est déjà utilisé. Aucun lancement.")
  verify(selected)
  discard tmuxVersion()
  let card = generatedCard(selected)
  verify(selected)
  if requireClean(root, checkout) != sha: refuse("Révision modifiée pendant la génération de la fiche.")
  let approval = %*{"plan_sha256": selected["plan_sha256"], "output": selected["output"],
    "source_sha": sha, "resumable": getBool(selected["recipe"], "resumable")}
  if getBool(selected["recipe"], "recipe_kit"):
    approval["recipe_kit"] = %true
  if modelRecipe(selected["recipe"]):
    approval["model_parallelism"] = %recipeModelWidth(project,selected["recipe"])
  if getBool(selected["recipe"],"independent"):
    let checkoutPath = common.getStr(checkout,"path")
    if reference.len == 0 or checkoutPath == common.getStr(project,"path") or
        not dirExists(checkoutPath / ".git") or symlinkExists(checkoutPath):
      refuse("La copie Git isolée du plan indépendant est absente.")
    approval["independent"] = %true
    approval["isolated_checkout"] = %checkoutPath
    if not approval.hasKey("model_parallelism"):
      approval["required_parallelism"] = selected["recipe"]["required_parallelism"]
  if reference.len > 0:
    if branchName(reference).len > 0: approval["test_branch"] = %branchName(reference)
  elif selected{"card_fields", "branch"} != nil:
    approval["test_branch"] = selected["card_fields"]["branch"]
  return prepareCard(root, store, checkout, card, previous, "", false, publish, approval)

proc approvePlan*(root: string, store: Store, project: JsonNode, fingerprint: string,
                  publish: bool): JsonNode =
  let name = common.getStr(project, "name")
  withProjectLocks(root, name):
    return approveLocked(root, store, project, fingerprint, publish)

proc numberedPlan(root, name: string, number: int): JsonNode =
  for record in receipts(root, name):
    if getInt(record, "number") == number:
      return record
  refuse("Aucun plan préparé pour cette fiche. Consultez omnitest config.")

proc unlockPrepared*(root: string, store: Store, project: JsonNode, number: int,
                     selector, terminatePid: string): tuple[report: JsonNode, code: int] =
  ## The historical launcher may itself own both locks, so a normal
  ## withProjectLocks would fail here. The fixed Linux helper authenticates
  ## the existing kernel lock inodes and rechecks the read-only run registry.
  ## Only an explicit PID can authorize termination; no runner is launched.
  let name = common.getStr(project, "name")
  let selected = numberedPlan(root, name, number)
  if cancellation(selected) != nil:
    refuse("Ce plan est déjà annulé. Aucune intervention sur un processus.")
  verify(selected)
  let aliases = if project.hasKey("index_aliases"): strings(project["index_aliases"]) else: newSeq[string]()
  let selectors = @[name, projectLabel(project), common.getStr(project,"path"), selector] & aliases
  let checked = runCmd(@["python3", "-I", "-S", "-c", LegacyApprovalLock,
    root, name, $(%aliases), $(%selectors), $number, common.getStr(selected,"plan_sha256"),
    getAppFilename(), terminatePid], env = nativeProtocolEnvironment(), timeoutSec = 20)
  if checked.code notin [0,2]:
    refuse("Inspection des verrous indisponible. Aucun déverrouillage confirmé.")
  try: result.report = parseJson(checked.output)
  except CatchableError: refuse("Diagnostic des verrous invalide. Aucun déverrouillage confirmé.")
  if result.report.kind != JObject or common.getStr(result.report,"project") != name or
      getInt(result.report,"number") != number or
      common.getStr(result.report,"plan_sha256") != common.getStr(selected,"plan_sha256"):
    refuse("Diagnostic des verrous incompatible avec le plan préparé.")
  if (checked.code == 0) != (common.getStr(result.report,"status") == "unlocked"):
    refuse("État des verrous non confirmé.")
  result.code = checked.code

proc approvePrepared*(root: string, store: Store, project: JsonNode, number: int,
                      publish: bool): JsonNode =
  let name = common.getStr(project, "name")
  withProjectLocks(root, name):
    let selected = numberedPlan(root, name, number)
    return approveLocked(root, store, project, common.getStr(selected, "plan_sha256"), publish)

proc cancelPrepared*(root: string, store: Store, project: JsonNode, number: int): JsonNode =
  ## Only a never-submitted plan can be cancelled by this command. Preserve
  ## the frozen receipt, plan, artifacts and lock inode; do not make a run.
  let name = common.getStr(project, "name")
  withProjectLocks(root, name):
    let selected = numberedPlan(root, name, number)
    let fingerprint = common.getStr(selected, "plan_sha256")
    for run in listRuns(store, name):
      if run.hasKey("card") and common.getStr(run["card"], "plan_sha256") == fingerprint:
        refuse("Ce plan a déjà été soumis. Utilisez status, stop ou resume avec son ID.")
    var marker = cancellation(selected)
    if marker == nil:
      marker = %*{"project": name, "number": number, "plan_sha256": fingerprint,
                  "output": selected["output"], "cancelled_at": nowIso()}
      writeJson(cancellationPath(selected), marker)
    result = summary(selected)
    result["status"] = %"cancelled"
    result["cancelled_at"] = marker["cancelled_at"]

proc interactivePlan*(root: string, store: Store, project: JsonNode, publish: bool): PlanLauncher =
  ## Preparation and submission hold both project locks. ConsentReader drops
  ## them only during human input and revalidates the batch on return.
  return proc(card: Card, previous: string, consent: ConsentReader): JsonNode =
    let fields = card.fields
    let number = $getInt(fields, "number")
    let budget = common.getStr(fields, "budget_usd")
    let recipe = common.getStr(fields, "recipe")
    var key = common.getStr(fields, "key_file")
    if key.len > 0: key = absolutePath(expandTilde(key), common.getStr(card.source, "directory"))
    stderr.writeLine("Préparation du plan " & projectLabel(project) & " — fiche " & number & "…")
    let prepared = prepareLocked(root, store, project, recipe, budget, key, number, fields)
    let output = common.getStr(prepared, "output")
    let plan = readProtocolJson(safePath(output, "plan.json"))
    let sha = common.getStr(prepared, "plan_sha256")
    stderr.writeLine("Projet " & projectLabel(project) & " · fiche " & number & " · recette " &
      (if recipe.len > 0: recipe else: "intégrée"))
    if prepared.hasKey("test_branch"): stderr.writeLine("Branche testée  " & common.getStr(prepared, "test_branch"))
    stderr.writeLine("Révision Git  " & common.getStr(prepared, "source_sha"))
    stderr.writeLine("Dossier de test  " & $(prepared["test_dir"]))
    stderr.writeLine("SHA-256  " & sha)
    let config = loadConfig(root)
    let isModel = modelRecipe(prepared["recipe"])
    let testWidth = if isModel: 1
      elif getBool(prepared["recipe"],"independent"): getInt(prepared["recipe"],"required_parallelism")
      else: getInt(project,"parallelism",1)
    stderr.writeLine("Capacité tests  " & $testWidth &
      " / plafond global " & $getInt(config,"max_parallelism",64))
    if isModel:
      stderr.writeLine("Capacité modèles  " & $recipeModelWidth(project,prepared["recipe"]) &
        " / projet " & $configuredModelWidth(project) &
        " / plafond global " & $getInt(config,"max_model_parallelism",10))
    elif not getBool(prepared["recipe"],"independent") and prepared["recipe"].hasKey("required_parallelism"):
      stderr.writeLine("Capacité minimale recette  " & $getInt(prepared["recipe"],"required_parallelism"))
    if prepared["recipe"].hasKey("providers"):
      stderr.writeLine("Fournisseurs  " & $prepared["recipe"]["providers"])
    if plan{"settings", "models"} != nil: stderr.writeLine("Modèles  " & $plan["settings"]["models"])
    if prepared.hasKey("jobs"): stderr.writeLine("Essais  " & $getInt(prepared, "jobs"))
    if prepared.hasKey("max_posts"): stderr.writeLine("Requêtes au maximum  " & $getInt(prepared, "max_posts"))
    stderr.writeLine("Plan  " & $(%(output / "plan.json")))
    if budget.len > 0: stderr.writeLine("Plafond  " & budget & " USD")
    stderr.writeLine("Plan conservé sans verrou pendant l’attente. Reprise : omnitest resume " &
      projectLabel(project) & " " & number & " --approve | --cancel")
    let prompt = if budget.len > 0: "Autoriser les tests payants de ce plan ? [oui/N] "
      else: "Aucun plafond déclaré. Autoriser l’exécution de ce plan ? [oui/N] "
    let answer = consent(prompt)
    if answer.strip.toLowerAscii notin ["oui", "o", "yes", "y"]:
      refuse("Lancement annulé. Le plan est conservé sans autorisation.")
    return approveLocked(root, store, project, sha, publish, previous, fields, prepared)
