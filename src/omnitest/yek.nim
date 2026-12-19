## Read project-specific secrets from the user's existing INI-style file.
## Values remain in memory; this module never imports, writes or changes them.
import std/[json, os, sets, strtabs, strutils]
import posix
import ./common, ./providers

type ProjectSecrets* = object
  status*: string
  source*: string
  section*: string
  values*: StringTableRef

const DefaultSecretsFile* = "/home/work/.sec/.yek"

proc canonicalProject*(name: string): string =
  result = name.strip.toLowerAscii
  if result == "nimagentlibrary": result = "nimagent"

proc credentialSection*(project: JsonNode): string =
  ## The optional binding is set locally, not by a manifest or remote card.
  common.getStr(project, "secrets_section", common.getStr(project, "name"))

proc emptySecrets(projectName, status: string): ProjectSecrets =
  ProjectSecrets(status: status, source: "", section: canonicalProject(projectName),
    values: newStringTable(modeCaseSensitive))

proc invalidLine(number: int, rule: string) {.noreturn.} =
  # Never include the source line, section name, variable name or value here.
  raise newException(OmniError, "Invalid .yek at line " & $number & ": " & rule)

proc validVariable(name: string): bool =
  if name.len == 0 or name[0] notin {'A'..'Z', '_'}: return false
  for character in name:
    if character notin {'A'..'Z', '0'..'9', '_'}: return false
  true

proc parseYek*(data, projectName: string): ProjectSecrets =
  ## Parse the complete file, but retain values only for the selected project.
  ## Comments occupy whole lines. Quoting only removes matching outer quotes;
  ## there is no interpolation, escape processing, command or shell execution.
  result = emptySecrets(projectName, "unmatched")
  let contents = if data.startsWith("\xEF\xBB\xBF"): data[3 ..< data.len] else: data
  var sections = initHashSet[string]()
  var variables = initHashSet[string]()
  var current = ""
  var lineNumber = 0
  for rawLine in contents.splitLines:
    inc lineNumber
    let line = rawLine.strip
    if line.len == 0 or line[0] in {'#', ';'}: continue
    if '\0' in line: invalidLine(lineNumber, "NUL characters are not permitted")
    if line[0] == '[':
      if line.len < 3 or line[^1] != ']' or line.find(']') != line.high or
          '[' in line[1 ..< line.high]:
        invalidLine(lineNumber, "expected a complete section header")
      current = canonicalProject(line[1 ..< line.high])
      if current.len == 0: invalidLine(lineNumber, "section name must not be empty")
      if current in sections:
        invalidLine(lineNumber, "duplicate section after project normalization")
      sections.incl current
      variables.clear()
      if current == result.section: result.status = "matched"
      continue
    if current.len == 0:
      invalidLine(lineNumber, "variables must belong to a section")
    let separator = line.find('=')
    if separator < 0: invalidLine(lineNumber, "expected KEY=value")
    let name = line[0 ..< separator].strip.toUpperAscii
    if not validVariable(name): invalidLine(lineNumber, "invalid environment variable name")
    if name in variables:
      invalidLine(lineNumber, "duplicate variable after case normalization")
    variables.incl name
    var value = line[separator + 1 ..< line.len].strip
    if value.len > 0 and value[0] in {'\'', '"'}:
      if value.len < 2 or value[^1] != value[0]:
        invalidLine(lineNumber, "unclosed quoted value")
      value = value[1 ..< value.high]
    if current == result.section: result.values[name] = value

proc readSecretsFile*(path: string, missing: var bool): string =
  # Open once and reject non-regular files before reading. O_NONBLOCK keeps a
  # mistakenly configured FIFO from hanging the CLI; regular files ignore it.
  let descriptor = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK)
  if descriptor < 0:
    if errno in [ENOENT, ENOTDIR]:
      missing = true
      return ""
    raise newException(OmniError, "Cannot read configured project secrets file")
  defer: discard posix.close(descriptor)
  var information: Stat
  if fstat(descriptor, information) != 0 or not S_ISREG(information.st_mode):
    raise newException(OmniError, "Project secrets source must be a readable regular file")
  var buffer: array[8192, char]
  while true:
    let count = posix.read(descriptor, addr buffer[0], buffer.len)
    if count < 0:
      if errno == EINTR: continue
      raise newException(OmniError, "Cannot read configured project secrets file")
    if count == 0: break
    let offset = result.len
    result.setLen(offset + count)
    copyMem(addr result[offset], addr buffer[0], count)

proc projectSecrets*(root: string, project: JsonNode): ProjectSecrets =
  ## Selection is based exclusively on the local registration.
  ## A manifest or another profile cannot select a different project's section.
  let config = loadConfig(root)
  if config.hasKey("secrets_file") and config["secrets_file"].kind != JString:
    raise newException(OmniError, "Project secrets file configuration must be a string")
  let source = common.getStr(config, "secrets_file", DefaultSecretsFile)
  let projectName = credentialSection(project)
  result = emptySecrets(projectName, "disabled")
  result.source = source
  if source.strip.len == 0: return
  if '\0' in source:
    raise newException(OmniError, "Invalid project secrets file configuration")
  # Relative configuration stays stable across CLI, controller and service cwd.
  let path = absolutePath(expandTilde(source), absolutePath(root)).normalizedPath
  var missing = false
  let contents = readSecretsFile(path, missing)
  if missing:
    result.status = "missing"
    return
  if path.toLowerAscii.endsWith(".md"):
    result = emptySecrets(projectName, "unmatched")
    for entry in parseMarkdown(contents, projectName, @[]):
      if entry.priority != high(int) or
          (project.hasKey("secrets_section") and entry.section != projectName.toLowerAscii): continue
      result.section = entry.section
      result.status = "matched"
      if not result.values.hasKey(entry.variable): result.values[entry.variable] = entry.value
  else:
    result = parseYek(contents, projectName)
  result.source = source
