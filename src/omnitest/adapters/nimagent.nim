## Explicit local initialization for the operator's approved context campaign.
## The preset is invoked once by the operator. Remote manifests cannot invoke
## it, expand its panel, allocate money, or change the project's credential key.
import std/[json, os, strutils]
import ../[common, manifest, native_bindings, campaign_protocol, projects, yek]

proc configureNimagentContext*(root: string, project, parsed: JsonNode,
                               parent: string, keyFile = "", selector = ""): JsonNode =
  if canonicalProject(common.getStr(project, "name")) != "nimagent":
    raise newException(OmniError, "The context migration is only defined for the locally registered NimAgent project")
  let campaign = selectedNativeCampaign(parsed, selector)
  if common.getStr(campaign, "adapter") != "nimagent" or
      common.getStr(campaign, "publication") != "native_with_central_index":
    raise newException(OmniError, "The approved context migration requires the NimAgent adapter and its native publication destination")
  let parameters = %*{"campaign_version": "context", "request_seconds": 120, "repetitions": 2}
  if campaign["parameters"] != parameters:
    raise newException(OmniError, "The manifest does not describe the approved context/120s/two-repetition campaign")
  if not parent.isAbsolute or not dirExists(parent):
    raise newException(OmniError, "The financial parent must be an existing absolute campaign directory")
  let parentPlan = readProtocolJson(parent / "plan.json")
  if common.getStr(parentPlan, "protocol") != "nimagent-live-campaign/1":
    raise newException(OmniError, "The supplied parent does not contain a recognized native campaign plan")
  let sha = currentSha(project)
  let dirty = runCmd(@["git", "status", "--porcelain", "--untracked-files=no"], common.getStr(project, "path"))
  if dirty.code != 0 or dirty.output.strip.len != 0:
    raise newException(OmniError, "Commit tracked changes before fixing the authorized native operator revision")
  let credentials = if keyFile.len > 0: absolutePath(expandTilde(keyFile))
    else: common.getStr(loadConfig(root), "secrets_file")
  if credentials.len == 0 or not credentials.isAbsolute:
    raise newException(OmniError, "Configure the shared key file or pass --key-file; its contents are not read during initialization")
  let scope = %*{"schema_version": 1,
    "request_id": common.getStr(campaign, "request_id"), "adapter": "nimagent",
    "parameters": parameters, "allowed_source_shas": [sha],
    "financial_parent": parent.normalizedPath,
    "budget_allowance": "openai-eur5-2026-12-13", "max_posts": 384,
    "publication": true}
  # Keep prior authorizations immutable: already submitted campaigns continue
  # to refer to their original local file even if a later request is configured.
  let directory = root / "native-authorizations" / common.getStr(project, "profile", common.getStr(project, "name"))
  let scopePath = directory / (digest($scope) & ".json")
  ensureState(root)
  if fileExists(scopePath):
    if readProtocolJson(scopePath) != scope:
      raise newException(OmniError, "The saved local authorization differs; evidence was preserved")
  else: writeJson(scopePath, scope)
  var configured = %*{"schema_version": 1, "project": common.getStr(project, "name"), "bindings": {}}
  for role, reference in campaign["bindings"]:
    case role
    of "financial_parent", "offline_evidence":
      configured["bindings"][reference.getStr] = %*{"kind": "path", "path": parent.normalizedPath}
    of "credentials":
      configured["bindings"][reference.getStr] = %*{"kind": "credentials", "key_file": credentials,
        "section": "nimagent", "allow_shared_key_file": true}
    of "authorization":
      configured["bindings"][reference.getStr] = %*{"kind": "authorization", "path": scopePath}
    of "budget_allowance":
      configured["bindings"][reference.getStr] = %*{"kind": "budget_allowance", "id": "openai-eur5-2026-12-13"}
    else: raise newException(OmniError, "Unsupported context binding role")
  let temporary = directory / (newId("references") & ".json")
  writeJson(temporary, configured)
  try: result = configureNativeBindings(root, project, temporary)
  finally:
    if fileExists(temporary): removeFile(temporary)
  result["request_id"] = %common.getStr(campaign, "request_id")
  result["source_sha"] = %sha
  result["authorization"] = %"existing operator decision; exact native plan still requires verification"
  result["next"] = %"omnitest plan nimagent, then omnitest nimagent"
