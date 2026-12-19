## Select registered identities consistently without renaming profiles or history.
import std/[json, os, strutils]
import ./common, ./storage, ./projects, ./yek

proc requireSelector(selector: string) =
  if selector.strip.len == 0 or '\0' in selector:
    raise newException(OmniError, "Project or campaign selector must be non-empty")

proc uniqueMatch(candidates: seq[JsonNode], selector: string): JsonNode =
  if candidates.len == 0: return newJNull()
  if candidates.len == 1: return candidates[0]
  var message = "Ambiguous project: " & $(%selector) &
    ". Use an exact registered name or checkout path:"
  for project in candidates:
    message.add "\n  " & $(%common.getStr(project, "name")) & "  " &
      $(%common.getStr(project, "path"))
  raise newException(OmniError, message)

proc registeredProject*(store: Store, selector: string): JsonNode =
  ## Exact stored identities win; only case and the documented NimAgent alias
  ## are normalized. Never guess a different repository from a similar name.
  requireSelector(selector)
  result = getProject(store, selector)
  if result.kind != JNull: return
  let records = listProjects(store)
  var matches: seq[JsonNode]
  for project in records:
    if common.getStr(project, "name").toLowerAscii == selector.toLowerAscii:
      matches.add project
  result = uniqueMatch(matches, selector)
  if result.kind != JNull: return
  matches.setLen(0)
  for project in records:
    if canonicalProject(common.getStr(project, "name")) == canonicalProject(selector):
      matches.add project
  result = uniqueMatch(matches, selector)
  if result.kind != JNull: return
  let requested = absolutePath(expandTilde(selector)).normalizedPath
  var physical = requested
  if dirExists(requested):
    try: physical = expandFilename(requested).normalizedPath
    except OSError: discard
  matches.setLen(0)
  for project in records:
    let path = common.getStr(project, "path")
    if path == requested or path == physical: matches.add project
  result = uniqueMatch(matches, selector)

proc projectByName*(root: string, store: Store, selector: string,
                    refresh = true): JsonNode =
  requireSelector(selector)
  result = registeredProject(store, selector)
  if result.kind != JNull: return
  if refresh:
    # A lookup should not repeat all discovery warnings or ordinary-directory
    # notices. Explicit discovery and doctor expose the full inventory.
    discard discoverProjects(root, store, quiet = true)
    result = registeredProject(store, selector)
    if result.kind != JNull: return
    if dirExists(expandTilde(selector)):
      return registerPath(root, store, selector, "")
  raise newException(OmniError, "Unknown project: " & $(%selector) &
    ". Run omnitest projects, or register its checkout path.")

proc selectRun*(root: string, store: Store, selector: string): JsonNode =
  requireSelector(selector)
  result = getRun(store, selector)
  if result.kind != JNull: return
  for candidate in listRuns(store):
    if candidate.hasKey("card") and common.getStr(candidate["card"], "session") == selector: return candidate
  var records = listRuns(store, selector)
  if records.len > 0: return records[0]
  let project = projectByName(root, store, selector, refresh = false)
  let name = common.getStr(project, "name")
  records = listRuns(store, name)
  if records.len == 0:
    raise newException(OmniError, "No campaign found for " & $(%name) &
      ". Start one with omnitest " & name & ".")
  result = records[0]
