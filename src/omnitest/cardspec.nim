## Untrusted card input. Only the normalized, non-credential fields are
## translated to a campaign. Never attach the raw card to a run or an error.
import std/[json, strutils, times, os]
from std/unicode import toLower
import ./common, ./yek

proc invalid(reason: string) {.noreturn.} =
  raise newException(OmniError, "Fiche invalide. " & reason)

proc fieldName(raw: string): string =
  let key = raw.strip(chars = {' ', '\t', '*', '`'}).toLower
    .replace("é", "e").replace("è", "e").replace("ê", "e").replace("à", "a")
    .replace(" ", "_").replace("-", "_").replace("’", "_").replace("'", "_")
  case key
  of "name", "project_name", "projet", "nom_du_projet", "nom", "project": "project"
  of "number", "id", "numero", "numero_de_la_fiche", "fiche", "card_number",
     "numero_du_test", "numero_de_test", "test_number": "number"
  of "version", "version_testee", "version_teste", "ref": "version"
  of "branch", "branche", "test_branch", "target_branch", "branche_cible", "branche_a_tester", "branche_de_test": "branch"
  of "start", "start_date", "date_de_depart", "date_de_debut", "debut": "start"
  of "end", "end_date", "date_de_fin", "fin": "end"
  of "environment", "env", "environnement", "environnement_de_tests": "environment"
  of "command", "test_command", "commande", "commande_de_test", "argv": "command"
  of "test_dir", "test_directory", "dossier_de_test", "dossier_de_tests": "test_dir"
  of "commands", "commandes", "tests": "commands"
  of "stop_on_error", "fail_fast", "arret_sur_erreur", "arreter_sur_erreur",
     "arret_en_cas_d_erreur": "stop_on_error"
  of "redo", "rerun", "a_refaire": "redo"
  of "results_branch", "result_branch", "branche_de_resultats", "branche_resultats": "results_branch"
  of "providers", "provider", "fournisseurs", "fournisseur": "providers"
  of "api_key", "cle_api", "clef_api": "api_key"
  of "key_file", "api_key_file", "fichier_de_cles", "emplacement_clef_api": "key_file"
  of "prepare", "preparation": "prepare"
  of "recipe", "recette": "recipe"
  of "budget_usd", "budget", "plafond_usd": "budget_usd"
  of "timeout_seconds", "delai": "timeout_seconds"
  else: invalid("Champ inconnu. Consulter la liste des champs dans docs/FICHES.md.")

proc parseLines(data: string): JsonNode =
  result = newJObject()
  for raw in data.splitLines:
    var line = raw.strip
    if line.len == 0 or line.startsWith("#") or line in ["---", "```"]: continue
    if line.startsWith("- ") or line.startsWith("* "): line = line[2..^1].strip
    if line.len >= 3 and line[0] == '[' and line[2] == ']' and line[1] in {'x','X',' '}:
      let name = fieldName(line[3..^1])
      if name notin ["redo", "stop_on_error"]: invalid("Case à cocher inattendue.")
      if result.hasKey(name): invalid("Champ en double.")
      result[name] = %(line[1] != ' ')
      continue
    let pos = line.find({':', '='})
    if pos < 1: invalid("Une ligne doit contenir champ = valeur ou champ : valeur.")
    let name = line[0..<pos].strip
    let value = line[pos+1..^1].strip.strip(chars = {'`'})
    if value.len == 0: continue
    if result.hasKey(name): invalid("Champ en double.")
    if value[0] in {'[', '{', '"'} and value.toLowerAscii notin ["[x]", "[ ]"]:
      result[name] = parseJson(value)
    else: result[name] = %value

proc positive(value: JsonNode): int =
  let text = if value.kind == JString: value.getStr else: $value
  if text.len == 0 or not text.allCharsInSet(Digits): invalid("Numéro ou délai entier attendu.")
  try: result = parseInt(text)
  except ValueError: invalid("Entier trop grand.")

proc asBool*(value: JsonNode): bool =
  if value.kind == JBool: return value.getBool
  if value.kind == JString:
    case value.getStr.toLowerAscii
    of "true", "oui", "vrai", "1", "[x]": return true
    of "false", "non", "faux", "0", "[ ]": return false
    else: discard
  invalid("Booléen attendu (true ou false).")

proc cardNumber*(filename: string, fallback = 1): int =
  let stem = if filename.toLowerAscii.endsWith(".json") or filename.toLowerAscii.endsWith(".md"):
      splitFile(filename).name else: filename
  var i = stem.len
  while i > 0 and stem[i-1] in Digits: dec i
  if i == stem.len: return fallback
  positive(%stem[i..^1])

proc isCard*(filename: string): bool =
  var name = filename.toLowerAscii
  if name.startsWith("."): name = name[1..^1]
  for suffix in [".json", ".md"]:
    if name.endsWith(suffix): name.setLen(name.len - suffix.len)
  for prefix in ["omnicard", "testcard"]:
    if name.startsWith(prefix):
      var tail = name[prefix.len..^1]
      if tail.len == 0: return true
      if tail[0] in {'-', '_', '.'}: tail = tail[1..^1]
      return tail.len > 0 and tail.allCharsInSet(Digits)

proc dateBound(text: string, last: bool): string =
  try:
    if text.len == 10:
      discard parse(text, "yyyy-MM-dd", utc())
      return text & (if last: "T23:59:59Z" else: "T00:00:00Z")
    discard parse(text, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
    return text
  except ValueError: invalid("Date attendue au format AAAA-MM-JJ ou AAAA-MM-JJTHH:MM:SSZ.")

proc window*(card: JsonNode): string =
  let current = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  if common.getStr(card, "start") > current: return "future"
  if common.getStr(card, "end", "9999") < current: return "expired"
  "ready"

proc identifiesTest(fields: JsonNode): bool =
  # A project name, credentials or control flags alone do not describe a test.
  for key in ["version", "branch", "start", "end", "prepare", "command", "commands", "recipe"]:
    if fields.hasKey(key): return true
  if fields.hasKey("providers") and fields["providers"].len > 0: return true
  if fields.hasKey("environment") and (fields["environment"].kind == JString or
      fields["environment"].len > 0): return true
  getBool(fields, "test_dir") or common.getStr(fields, "test_dir").len > 0

proc parseCard*(contents, filename, project: string, settingOnly = false, alias = ""): JsonNode =
  let data = contents.strip
  if data.len == 0 or data.len > 1024*1024 or '\0' in data:
    invalid("Contenu vide, binaire ou supérieur à 1 Mio.")
  var raw: JsonNode
  try: raw = if data[0] == '{': parseJson(data) else: parseLines(data)
  except OmniError: raise
  except CatchableError: invalid("Vérifier le JSON ou les lignes champ = valeur.")
  if raw.kind != JObject: invalid("Objet JSON attendu.")
  result = newJObject()
  for key, value in raw:
    let name = fieldName(key)
    if result.hasKey(name): invalid("Champ en double.")
    if value.kind == JNull or (value.kind == JString and value.getStr.strip.len == 0): continue
    case name
    of "recipe":
      if value.kind == JObject: result[name] = value
      elif value.kind == JString and value.getStr.strip.allCharsInSet(IdentChars + {'-'}):
        result[name] = %value.getStr.strip
      else: invalid("Recette attendue sous forme de nom ou d’objet JSON.")
    of "budget_usd":
      if value.kind notin {JInt, JFloat, JString}: invalid("Montant en dollars attendu.")
      result[name] = %(if value.kind == JString: value.getStr.strip else: $value)
    of "number", "timeout_seconds": result[name] = %positive(value)
    of "redo", "stop_on_error": result[name] = %asBool(value)
    of "commands":
      if value.kind != JArray or value.len == 0: invalid("Liste de commandes attendue.")
      result[name] = newJArray()
      for command in value:
        let argv = if command.kind == JString: parseCmdLine(command.getStr) else: strings(command)
        if argv.len == 0 or argv[0].strip.len == 0: invalid("Commande vide.")
        result[name].add(%argv)
    of "test_dir", "results_branch":
      if value.kind == JBool or value.getStr.toLowerAscii in ["true", "false"]:
        result[name] = %asBool(value)
      elif value.kind == JString: result[name] = value
      else: invalid("Un chemin, une branche ou un booléen est attendu.")
    of "providers":
      let requested = if value.kind == JString: value.getStr.replace(',', ' ').splitWhitespace else: strings(value)
      var names: seq[string]
      for item in requested:
        let provider = item.toLowerAscii
        if provider.len == 0 or not provider.allCharsInSet(IdentChars):
          invalid("Nom de fournisseur invalide.")
        if provider notin names: names.add provider
      result[name] = %names
    of "command", "prepare":
      let argv = if value.kind == JString: parseCmdLine(value.getStr) else: strings(value)
      if argv.len == 0 or argv[0].strip.len == 0: invalid("Commande vide.")
      result[name] = %argv
    of "environment":
      if value.kind == JObject:
        for variable, entry in value:
          if entry.kind != JString or variable.toLowerAscii.endsWith("_api_key"):
            invalid("Utiliser des valeurs texte et placer les clés dans key_file ou api_key.")
      elif value.kind != JString: invalid("Environnement texte ou objet attendu.")
      result[name] = value
    of "start", "end": result[name] = %dateBound(value.getStr, name == "end")
    else:
      if value.kind != JString or '\0' in value.getStr: invalid("Valeur texte attendue.")
      result[name] = %value.getStr.strip
  if canonicalProject(common.getStr(result, "project", project)) notin
      [canonicalProject(project), canonicalProject(alias)]:
    invalid("Le projet indiqué ne correspond pas au nom enregistré.")
  if common.getStr(result, "start") > common.getStr(result, "end", "9999"):
    invalid("La fin précède le début.")
  if not result.hasKey("number"):
    let number = cardNumber(filename, -1)
    if number < 0 and not settingOnly and not identifiesTest(result):
      invalid("Précisez le numéro du test dans la fiche ou son nom, une version, une commande ou un autre paramètre de test.")
    # Retain the original index of existing unnumbered cards.
    result["number"] = %(if number < 0: 1 else: number)
  if result.hasKey("branch") and result.hasKey("version"):
    invalid("Choisir branch ou version pour désigner la révision à tester.")
  if result.hasKey("budget_usd") and not result.hasKey("recipe"):
    invalid("Un budget exige une recette avec approbation.")
  if result.hasKey("recipe"):
    for key in result.keys:
      if key notin ["number", "project", "branch", "version", "recipe", "budget_usd", "start", "end", "redo", "key_file"]:
        invalid("Une recette définit ses propres options de test. Vérifiez les champs de la fiche.")
    if getBool(result, "redo") or getInt(result, "number") notin 1..999999999:
      invalid("Une recette demande un numéro positif et interdit la répétition automatique.")
  if not result.hasKey("providers"): result["providers"] = newJArray()
  if result.hasKey("commands") and result.hasKey("command"):
    invalid("Choisir command ou commands.")
  if result.hasKey("api_key") and result.hasKey("key_file"):
    invalid("Choisir api_key ou key_file.")
  if result.hasKey("api_key") and result["providers"].len > 1:
    invalid("Indiquer au maximum un fournisseur pour une clé directe.")

proc readCardFile*(path: string): string =
  if symlinkExists(path) or not fileExists(path) or getFileSize(path) > 1024*1024:
    invalid("Fichier ordinaire requis (1 Mio au maximum).")
  var missing = false
  result = readSecretsFile(path, missing)
  if missing: invalid("Fichier disparu.")
