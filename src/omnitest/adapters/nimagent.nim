## Explicit local initialization for the operator's approved context campaign.
## The preset is invoked once by the operator. Remote manifests cannot invoke
## it, expand its panel, allocate money, or change the project's credential key.
import std/[json, os, strutils, algorithm]
import posix
import ../[common, manifest, native_bindings, campaign_protocol, projects, yek]

proc preservationFailure(message: string) {.noreturn.} =
  raise newException(OmniError, "Native source preservation: " & message & "; no checkout was synchronized")

proc optionalEvidence(path: string): JsonNode =
  var information: Stat
  if lstat(path.cstring, information) != 0:
    if errno == ENOENT: return newJNull()
    preservationFailure("the configured campaign evidence cannot be inspected")
  if not S_ISREG(information.st_mode):
    preservationFailure("campaign evidence must be regular files, not symbolic links or special files")
  readProtocolJson(path)

proc sameCheckout(first, second: string): bool =
  if first.len == 0 or second.len == 0 or '\0' in first or '\0' in second or
      not first.isAbsolute or not second.isAbsolute:
    preservationFailure("an operator repository path is missing or invalid")
  if first.normalizedPath == second.normalizedPath: return true
  if dirExists(first) and dirExists(second):
    try: return sameFile(first, second)
    except OSError: preservationFailure("operator repository paths cannot be compared")

proc canonicalPlanHash(path: string): string =
  # Match NimAgent's Python JSON canonicalization, including Unicode escaping
  # and floating point representation. This fixed isolated standard-library
  # program reads one bounded regular plan; no project code or keys are loaded.
  const script = """import hashlib,json,os,stat,sys
fd=os.open(sys.argv[1],os.O_RDONLY|os.O_NONBLOCK|os.O_NOFOLLOW)
with os.fdopen(fd,'rb') as stream:
    info=os.fstat(stream.fileno())
    if not stat.S_ISREG(info.st_mode) or info.st_size>8388608: raise ValueError()
    data=stream.read(8388609)
    if len(data)>8388608: raise ValueError()
    value=json.loads(data)
print(hashlib.sha256(json.dumps(value,sort_keys=True,separators=(',',':'),allow_nan=False).encode()).hexdigest())
"""
  let checked = runCmd(@["python3", "-I", "-S", "-c", script, path],
    env = nativeProtocolEnvironment(), timeoutSec = 15)
  result = checked.output.strip
  if checked.code != 0 or not validHex(result, 64):
    preservationFailure("the existing native plan fingerprint cannot be verified")

proc validateOperatorEvidence(directory: string, owner, plan: JsonNode): JsonNode =
  if owner.kind != JObject or plan.kind != JObject or
      common.getStr(owner, "protocol") != "nimagent-live-campaign/1" or
      common.getStr(plan, "protocol") != "nimagent-live-campaign/1" or
      not validProtocolId(common.getStr(plan, "campaign_id")) or
      common.getStr(owner, "campaign_id") != common.getStr(plan, "campaign_id") or
      not validHex(common.getStr(owner, "operator_sha"), 40) or
      not validHex(common.getStr(owner, "sdk_sha"), 40) or
      common.getStr(owner, "operator_sha") != common.getStr(plan, "operator_sha") or
      common.getStr(owner, "sdk_sha") != common.getStr(plan, "sdk_sha"):
    preservationFailure("the historical operator identity does not match its native plan")
  let repository = common.getStr(owner, "repository")
  if repository.len == 0 or not repository.isAbsolute or '\0' in repository:
    preservationFailure("the historical operator repository is not an absolute path")
  let invocation = optionalEvidence(directory / "invocation.json")
  if invocation.kind != JNull:
    if common.getStr(invocation, "protocol") != "nimagent-invocation/1" or
        not sameCheckout(common.getStr(invocation, "repository"), repository) or
        common.getStr(invocation, "operator_sha") != common.getStr(owner, "operator_sha") or
        not sameCheckout(common.getStr(invocation, "output"), directory):
      preservationFailure("the historical invocation disagrees with its operator identity")
  %*{"repository": repository, "operator_sha": common.getStr(owner, "operator_sha"),
    "campaign_id": common.getStr(owner, "campaign_id"), "output": directory}

proc claimedSuccessor(parent: string): JsonNode =
  let claim = optionalEvidence(parent / "budget-successor.json")
  if claim.kind == JNull: return newJNull()
  let identifier = common.getStr(claim, "campaign_id")
  let fingerprint = common.getStr(claim, "plan_sha256")
  if common.getStr(claim, "protocol") != "nimagent-budget-continuation/1" or
      not validProtocolId(identifier) or not validHex(fingerprint, 64):
    preservationFailure("the financial successor claim is invalid")
  var siblings: seq[string]
  for kind, path in walkDir(parentDir(parent)):
    if kind == pcDir: siblings.add(path)
    if siblings.len > 4096:
      preservationFailure("too many campaign siblings prevent a bounded successor inspection")
  siblings.sort()
  var matches: seq[JsonNode]
  var candidates = 0
  for directory in siblings:
    var owner: JsonNode
    try: owner = optionalEvidence(directory / "owner.json")
    except CatchableError: continue # Unrelated siblings may have no usable owner.
    if common.getStr(owner, "campaign_id") != identifier: continue
    inc candidates
    if candidates > 64:
      preservationFailure("too many matching owners prevent a bounded successor inspection")
    let plan = optionalEvidence(directory / "plan.json")
    if plan.kind == JNull:
      preservationFailure("a claimed successor has no native plan")
    if canonicalPlanHash(directory / "plan.json") != fingerprint: continue
    matches.add(validateOperatorEvidence(directory, owner, plan))
  if matches.len != 1:
    preservationFailure("the claimed successor is missing, ambiguous or inconsistent; inspect its preserved evidence")
  matches[0]

proc guardNimagentDiscoverySync*(root: string, project, parsed: JsonNode): bool =
  ## True means preserve the current checkout and adopt from native receipts.
  ## With a legacy/missing manifest, the caller must diagnose that prerequisite
  ## rather than synchronizing this historical operator to obtain a new fiche.
  var knownNative = false
  if isNativeManifest(parsed):
    for campaign in parsed["campaigns"]:
      if common.getStr(campaign, "adapter") == "nimagent": knownNative = true
  if not knownNative and canonicalProject(common.getStr(project, "name")) != "nimagent": return false
  let configured = optionalEvidence(nativeBindingsPath(root, project))
  if configured.kind == JNull:
    if knownNative:
      preservationFailure("configure local NimAgent bindings before updating its discovery checkout")
    return false
  if getInt(configured, "schema_version") != 1 or
      common.getStr(configured, "project") != common.getStr(project, "name") or
      not configured.hasKey("bindings") or configured["bindings"].kind != JObject:
    preservationFailure("the local native binding configuration is invalid")
  var parents: seq[string]
  for reference, binding in configured["bindings"]:
    # Explicit local path records can be inspected even before a v2 manifest
    # has been installed. Never derive paths or roles from project/ref names.
    if common.getStr(binding, "kind") != "path": continue
    let path = common.getStr(binding, "path")
    if path.len == 0 or not path.isAbsolute or '\0' in path or not dirExists(path):
      preservationFailure("a configured native evidence directory is unavailable")
    if path.normalizedPath notin parents: parents.add(path.normalizedPath)
  if knownNative and parents.len == 0:
    preservationFailure("the local native bindings contain no evidence directory")
  for parent in parents:
    let successor = claimedSuccessor(parent)
    if successor.kind == JObject:
      if sameCheckout(common.getStr(successor, "repository"), common.getStr(project, "path")):
        result = true
    let owner = optionalEvidence(parent / "owner.json")
    if common.getStr(owner, "protocol") != "nimagent-live-campaign/1": continue
    let plan = optionalEvidence(parent / "plan.json")
    let activeParent = validateOperatorEvidence(parent, owner, plan)
    let summary = optionalEvidence(parent / "summary.json")
    if summary.kind != JNull and getBool(summary, "complete"):
      if common.getStr(summary, "protocol") != "nimagent-live-campaign/1" or
          common.getStr(summary, "campaign_id") != common.getStr(plan, "campaign_id") or
          common.getStr(summary, "plan_sha256") != canonicalPlanHash(parent / "plan.json"):
        preservationFailure("the financial parent's completion summary does not match its native identity")
      continue
    if sameCheckout(common.getStr(activeParent, "repository"), common.getStr(project, "path")):
      preservationFailure("the discovery checkout belongs to an unfinished financial parent; complete or resume that native campaign first")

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
  let successor = claimedSuccessor(parent)
  let repository = if successor.kind == JObject: common.getStr(successor, "repository")
    else: common.getStr(project, "path")
  let sha = if successor.kind == JObject: common.getStr(successor, "operator_sha")
    else: currentSha(project)
  let observed = runCmd(@["git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
    "rev-parse", "--verify", "HEAD^{commit}"], repository, nativeProtocolEnvironment())
  let dirty = runCmd(@["git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
    "status", "--porcelain", "--untracked-files=normal"], repository, nativeProtocolEnvironment())
  if observed.code != 0 or observed.output.strip != sha:
    raise newException(OmniError, "Restore the recorded native operator revision before fixing its authorization")
  if dirty.code != 0 or dirty.output.strip.len != 0:
    raise newException(OmniError, "Restore a clean original operator checkout before fixing its authorization")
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
