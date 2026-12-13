## Public native campaign metadata is an explicit projection. Private paths,
## subprocess output, credentials, prompts, and arbitrary adapter messages are
## never copied into a status display or a central report.
import std/[json, strutils]
import ./common, ./campaign_protocol

proc field(node: JsonNode, key: string): JsonNode =
  if node != nil and node.kind == JObject and node.hasKey(key): node[key]
  else: newJNull()

proc scalars(source, target: JsonNode, names: openArray[string],
             kinds: set[JsonNodeKind]) =
  for name in names:
    if source == nil or source.kind != JObject or not source.hasKey(name): continue
    let value = field(source, name)
    if value.kind in kinds: target[name] = value

proc enumeration(source, target: JsonNode, name: string, values: openArray[string]) =
  let value = common.getStr(source, name)
  if value in values: target[name] = %value

proc numbers(source: JsonNode): JsonNode =
  result = newJObject()
  scalars(source, result, ["passed", "failed", "blocked", "indeterminate", "not_started",
    "pending", "running", "completed", "total", "trajectories", "questions", "physical_posts",
    "max_posts", "admitted_posts", "reserved_posts", "uncertain_posts", "unresolved_attempts", "known_cost_usd_micros", "cost_usd_micros",
    "spent_usd_micros", "held_usd_micros", "holds_usd_micros", "reserved_usd_micros",
    "available_usd_micros", "limit_usd_micros", "budget_usd_micros", "cap_usd_micros",
    "accounted_usd_micros", "carryover_usd_micros", "remaining_usd_micros", "requests", "input_tokens", "output_tokens",
    "cached_input_tokens", "reasoning_tokens", "reused", "executed", "refused"],
    {JInt, JFloat, JNull})

proc nativeResultProjection*(status: JsonNode): JsonNode =
  result = %*{"execution": {}, "harness": {}, "results": {}, "budget": {}, "progress": {}}
  let execution = field(status, "execution")
  enumeration(execution, result["execution"], "state",
    ["planned", "prepared", "running", "paused", "interrupted", "completed", "blocked", "refused", "unknown"])
  scalars(execution, result["execution"], ["complete", "resumable"], {JBool})
  let harness = field(status, "harness")
  scalars(harness, result["harness"], ["qualified", "source_clean", "invalid_harness"], {JBool, JNull})
  enumeration(harness, result["harness"], "state", ["qualified", "unqualified", "invalid_harness", "unknown"])
  let tests = field(status, "results")
  result["results"] = numbers(tests)
  result["results"]["counts"] = numbers(field(tests, "counts"))
  result["progress"] = numbers(field(status, "progress"))
  let budget = field(status, "budget")
  result["budget"] = numbers(budget)
  result["budget"]["providers"] = newJObject()
  let providers = field(budget, "providers")
  if providers.kind == JObject:
    # Provider account IDs and arbitrary mapping keys are private. These are
    # provider labels, not account identities or permission to spend.
    for provider in ["openai", "ollama", "anthropic", "gemini", "local", "fixture"]:
      let value = field(providers, provider)
      if value.kind == JObject: result["budget"]["providers"][provider] = numbers(value)
  if field(status, "preparation").kind == JObject:
    result["preparation"] = numbers(status["preparation"])

proc publicationReceiptProjection*(receipt: JsonNode): JsonNode =
  result = newJObject()
  enumeration(receipt, result, "state", ["pending", "published", "disabled", "conflict", "blocked"])
  enumeration(receipt, result, "status", ["pending", "published", "disabled", "conflict", "blocked"])
  for name in ["commit", "commit_sha", "source_sha"]:
    let value = common.getStr(receipt, name)
    if validHex(value, 40) or validHex(value, 64): result[name] = %value
  for name in ["manifest_sha256", "bundle_sha256", "plan_sha256"]:
    let value = common.getStr(receipt, name)
    if validHex(value, 64): result[name] = %value
  let branch = common.getStr(receipt, "branch")
  if branch.len > 0 and branch.len < 160 and not branch.contains(".."):
    var valid = true
    for character in branch:
      if character notin {'a'..'z', 'A'..'Z', '0'..'9', '/', '_', '-', '.'}: valid = false
    if valid: result["branch"] = %branch
  let path = common.getStr(receipt, "path").strip(chars = {'/'}, leading = false)
  if path.startsWith("campaigns/") and validProtocolId(path[10..^1]): result["path"] = %path
  # Canonical HTTPS GitHub result URLs only; never credentials or query strings.
  let url = common.getStr(receipt, "url")
  if url.startsWith("https://github.com/") and '?' notin url and '#' notin url and '@' notin url and
      '\n' notin url and '\r' notin url and url.len <= 1024:
    result["url"] = %url
  let files = field(receipt, "files")
  if files.kind == JObject:
    result["files"] = newJObject()
    for name in ["plan.json", "receipts.json", "budget.json", "report.json", "manifest.json",
                 "context-comparison.json", "preflight.json"]:
      let fingerprint = common.getStr(files, name)
      if validHex(fingerprint, 64) or validHex(fingerprint, 40): result["files"][name] = %fingerprint

proc nativeProjection*(run: JsonNode, includePublication = true): JsonNode =
  let native = field(run, "native")
  result = %*{"protocol": NativeProtocol}
  let campaign = field(native, "campaign")
  for pair in [("adapter", common.getStr(native, "adapter", common.getStr(campaign, "adapter"))),
               ("campaign", common.getStr(campaign, "id")),
               ("request_id", common.getStr(campaign, "request_id")),
               ("native_campaign_id", common.getStr(native, "native_campaign_id"))]:
    if validProtocolId(pair[1]): result[pair[0]] = %pair[1]
  for name in ["source_sha", "plan_sha256"]:
    let value = common.getStr(native, name)
    if validHex(value, (if name == "plan_sha256": 64 else: 40)): result[name] = %value
  let status = if not includePublication and native.hasKey("report_status"):
    native["report_status"] else: field(native, "status")
  result["result"] = nativeResultProjection(status)
  enumeration(native, result, "origin", ["omnitest", "tmux", "adopted", "external", "historical"])
  if includePublication:
    let publication = field(field(native, "status"), "publication")
    result["publication"] = publicationReceiptProjection(publication)
    if field(publication, "receipt").kind == JObject:
      result["publication"]["receipt"] = publicationReceiptProjection(publication["receipt"])
    if field(native, "publication").kind == JObject:
      result["publication"] = publicationReceiptProjection(native["publication"])
      if field(native["publication"], "receipt").kind == JObject:
        result["publication"]["receipt"] = publicationReceiptProjection(native["publication"]["receipt"])
    if result["publication"].hasKey("receipt"):
      let receipt = result["publication"]["receipt"]
      var repository = common.getStr(run, "source_repository")
      if repository.startsWith("git@github.com:"):
        repository = "https://github.com/" & repository[15..^1]
      if repository.endsWith(".git"): repository = repository[0..^5]
      if repository.startsWith("https://github.com/") and '@' notin repository and
          '?' notin repository and '#' notin repository and '\n' notin repository and '\r' notin repository and
          common.getStr(receipt, "commit").len > 0 and common.getStr(receipt, "path").len > 0:
        receipt["url"] = %(repository & "/tree/" & common.getStr(receipt, "commit") & "/" & common.getStr(receipt, "path"))
    let tmux = field(native, "tmux")
    if tmux.kind == JObject:
      result["tmux"] = newJObject()
      for name in ["session", "session_name", "session_id", "window_id", "pane_id"]:
        let value = common.getStr(tmux, name)
        if value.len > 0 and value.len < 120:
          var valid = true
          for character in value:
            if character notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '$', '@', '%'}: valid = false
          if valid: result["tmux"][name] = %value
