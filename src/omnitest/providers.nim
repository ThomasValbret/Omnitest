## Markdown provider labels and project section precedence.
import std/[strutils, algorithm]
import ./common

type Key* = object
  section*, provider*, variable*, value*: string
  priority*: int

const Known = ["openai", "ollama", "mistral", "anthropic", "gemini", "groq",
               "deepseek", "cohere", "openrouter", "xai", "huggingface"]

proc identify*(label, value: string, requested: seq[string]): string =
  let lower = label.toLowerAscii
  for provider in @Known & requested:
    if provider in lower and provider.len > result.len: result = provider
  if result.len > 0: return
  # Only distinctive, documented prefixes. A generic sk- is ambiguous.
  if value.startsWith("sk-ant-"): return "anthropic"
  if value.startsWith("sk-proj-"): return "openai"
  if value.startsWith("sk-or-v1-"): return "openrouter"
  if value.startsWith("hf_"): return "huggingface"
  if lower.endsWith("_api_key") and lower.len > 8 and lower.allCharsInSet(IdentChars):
    return lower[0..^9]

proc parseMarkdown*(data, project: string, requested: seq[string]): seq[Key] =
  let target = project.toLowerAscii
  var section = ""
  var exact = false
  for raw in data.splitLines:
    var line = raw.strip
    if line.len == 0 or line.startsWith("```") or line == "---": continue
    let heading = line.startsWith("#")
    line = line.strip(leading = true, trailing = false, chars = {'#', '*', ' ', '\t', '`'})
    if line.startsWith("- "): line = line[2..^1].strip
    if line.len == 0: continue
    let splitAt = line.find({':', '=', ' ', '\t'})
    if heading or splitAt < 0 or line[^1] in {':', '='} and
        line[splitAt..^1].strip(chars = {' ', '\t', ':', '='}).len == 0:
      section = line.strip(chars = {':', '=', ' ', '*', '`', '[', ']'}).toLowerAscii
      if section == target: exact = true
      continue
    if section.len == 0 or section notin target: continue
    let label = line[0..<splitAt].strip(chars = {'*', '`'})
    var value = line[splitAt..^1].strip
    if value.len > 0 and value[0] in {':', '='}: value = value[1..^1].strip
    value = value.strip(chars = {'"', '\'', '`', ' ', '\t'})
    let provider = identify(label, value, requested)
    if provider.len == 0 or value.len == 0: continue
    if '\0' in value: raise newException(OmniError, "Clé Markdown invalide.")
    result.add Key(section: section, provider: provider, variable: provider.toUpperAscii & "_API_KEY",
      value: value, priority: section.len)
  result.sort(proc(a, b: Key): int = cmp(b.priority, a.priority))
  for entry in result.mitems:
    if entry.section == target or (not exact and entry.section == result[0].section):
      entry.priority = high(int)
