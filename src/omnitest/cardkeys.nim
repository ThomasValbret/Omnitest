## Provider selection is tied to the registered alias, never to a name chosen
## by a remote file. Store only references and the user's provider choice.
import std/[json, os, strtabs, strutils, terminal]
import ./[common, cardspec, yek, providers]

proc keySource*(root, directory: string, card: JsonNode, local: bool): string =
  let specified = common.getStr(card, "key_file")
  if specified.len > 0:
    if local and expandTilde(specified).isAbsolute: return expandTilde(specified)
    return safePath(directory, specified)
  let config = loadConfig(root)
  let configured = common.getStr(config, "secrets_file")
  if configured == "": return ""
  if configured == DefaultSecretsFile:
    for base in strings(config["roots"]):
      for name in [".sec/keys.md", "keys.md", ".sec/.yek"]:
        if fileExists(base / name): return safePath(base, name)
  absolutePath(expandTilde(configured), root).normalizedPath

proc available(inputs: JsonNode, project: string): seq[Key] =
  let requested = strings(inputs["providers"])
  let section = common.getStr(inputs, "secrets_section", project)
  let path = common.getStr(inputs, "key_file")
  var direct = ""
  if inputs.hasKey("inline"):
    let source = inputs["inline"]
    let directory = common.getStr(source, "directory")
    let filename = common.getStr(source, "filename")
    let blob = common.getStr(source, "blob")
    let contents = if blob.len == 0: readCardFile(safePath(directory, filename))
      else: checkedCmd(@["git", "cat-file", "blob", blob], directory)
    if digest(contents.strip) != common.getStr(source, "fingerprint"):
      raise newException(OmniError, "La fiche contenant la clé a changé.")
    direct = common.getStr(parseCard(contents, filename, project, alias = common.getStr(source, "project_label")), "api_key")
  elif path.len > 0:
    var missing = false
    let contents = readSecretsFile(path, missing)
    if missing and getBool(inputs, "explicit"):
      raise newException(OmniError, "Fichier de clés introuvable. Vérifier key_file.")
    if missing: return
    if path.toLowerAscii.endsWith(".yek") or path.toLowerAscii.endsWith(".ini"):
      let selected = parseYek(contents, section)
      for name, value in selected.values:
        let provider = identify(name, value, requested)
        if provider.len > 0 and value.len > 0:
          result.add Key(provider: provider, variable: name, value: value, priority: high(int))
      return
    if getBool(inputs, "explicit") and contents.strip.splitWhitespace.len == 1 and
        not path.toLowerAscii.endsWith(".md"):
      direct = contents.strip
    else:
      for entry in parseMarkdown(contents, section, requested):
        if not inputs.hasKey("secrets_section") or entry.section == section.toLowerAscii:
          result.add entry
      return
  if direct.len > 0:
    var provider = if requested.len == 1: requested[0] else: identify("", direct, @[])
    if provider.len == 0: provider = "api"
    let variable = if provider == "api": "API_KEY" else: provider.toUpperAscii & "_API_KEY"
    result.add Key(provider: provider, variable: variable, value: direct, priority: high(int))

proc chooseKeys*(inputs: JsonNode, project, alternative: string) =
  let keys = available(inputs, project)
  if keys.len == 0 and getBool(inputs, "explicit"):
    raise newException(OmniError, "Aucune clé utilisable dans key_file pour ce projet.")
  var choices, selected, missing: seq[string]
  for k in keys:
    if k.provider notin choices: choices.add k.provider
    if k.priority == high(int) and k.provider notin selected: selected.add k.provider
  let requested = strings(inputs["providers"])
  for provider in requested:
    if provider notin selected: missing.add provider
  if alternative.len > 0 or missing.len > 0:
    var choice = alternative.toLowerAscii
    let message = "Fournisseur demandé indisponible. Choix possibles (--provider) : " &
      (if choices.len == 0: "aucun. Vérifier le fichier de clés." else: choices.join(", "))
    if choice.len == 0 and choices.len > 0 and stdin.isatty:
      stderr.write(message & "\nFournisseur de remplacement (Entrée pour ignorer) ? ")
      discard stdin.readLine(choice)
      choice = choice.strip.toLowerAscii
    if choice notin choices: raise newException(OmniError, message)
    inputs["fallback"] = %choice
    selected.setLen(0)
    for name in requested:
      if name notin missing: selected.add name
    if choice notin selected: selected.add choice
  elif requested.len > 0:
    selected = requested
  inputs["selected"] = %selected

proc cardSecrets*(project: JsonNode): ProjectSecrets =
  let inputs = project["card_inputs"]
  let name = common.getStr(project, "name")
  let entries = available(inputs, name)
  result.values = newStringTable(modeCaseSensitive)
  for provider in strings(inputs["selected"]):
    var count = 0
    var section = ""
    for entry in entries:
      if entry.provider != provider: continue
      if entry.priority != high(int) and common.getStr(inputs, "fallback") != provider: continue
      if count == 0: section = entry.section
      if entry.section != section: continue
      inc count
      let variable = if count == 1: entry.variable else: entry.variable & "_" & $count
      result.values[variable] = entry.value
    if count == 0: raise newException(OmniError, "Clé sélectionnée indisponible.")
