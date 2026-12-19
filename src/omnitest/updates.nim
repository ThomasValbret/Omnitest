## Fast-forward a registered checkout while preserving campaign workspaces.
import std/[json, os]
import ./[common, github, projects, storage, native_bindings, diagnostics]
import ./adapters/nimagent

proc protectCheckout*(root: string, project: JsonNode) =
  # Consult explicit native bindings even when the checkout has a legacy
  # manifest. A fresh checkout with no historical bindings can be updated.
  let parsed = if fileExists(nativeBindingsPath(root, project)): inspectManifest(project).value else: nil
  if guardNimagentDiscoverySync(root, project, parsed):
    raise newException(OmniError, "Dépôt historique protégé. Utilisez une copie distincte.")

proc canUpdate*(project: JsonNode): bool =
  let remote = common.getStr(project, "remote")
  not getBool(project, "local") and (isGithub(remote) or localRemote(remote))

proc requireIdle*(store: Store, project: JsonNode) =
  for run in listRuns(store, common.getStr(project, "name")):
    if not getBool(run, "execution_complete") and
        (not getBool(run, "complete") or run.hasKey("native") or
         (run.hasKey("card") and run["card"].hasKey("plan_sha256"))):
      raise newException(OmniError, "Campagne en cours ou à reprendre. Dossier conservé. Consulter omnitest status.")

proc updateRegistered*(root: string, store: Store, project: JsonNode, checkOnly: bool): JsonNode =
  let name = common.getStr(project, "name")
  if not canUpdate(project):
    return %*{"project": name, "status": "local"}
  let owner = acquireLock(root / "locks" / ("project-" & digest(name) & ".lock"))
  defer: releaseLock(owner)
  let worker = acquireLock(root / "locks" / ("worker-" & digest(name) & ".lock"))
  defer: releaseLock(worker)
  if not checkOnly:
    requireIdle(store, project)
    protectCheckout(root, project)
  updateRefs(project, false)
  result = advanceBranch(project, checkOnly)
  project["availability"] = projectAvailability(project)
  putProject(store, project)
