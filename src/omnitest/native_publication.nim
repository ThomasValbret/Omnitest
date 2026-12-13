## Independent native and central outboxes. This path contains no start/resume
## operation and can be retried after Git failure without a provider request.
import std/[json, os]
import ./common, ./storage, ./campaign_protocol, ./publisher

proc node(node: JsonNode, key: string): JsonNode =
  if node != nil and node.kind == JObject and node.hasKey(key): node[key]
  else: newJObject()

proc finishNativePublication*(root: string, store: Store, run: JsonNode, explicit = false) =
  if not run.hasKey("native"):
    raise newException(OmniError, "Campaign does not use a native adapter")
  let lock = acquireLock(root / "locks" / ("native-publication-" & common.getStr(run, "id") & ".lock"))
  defer: releaseLock(lock)
  if not getBool(run, "execution_complete"):
    # Local, explicitly provisional views remain replaceable until native
    # execution is terminal. They never occupy a final remote run identity.
    discard writeReports(root, run)
    return
  let native = run["native"]
  if not native.hasKey("report_status"):
    native["report_status"] = node(native, "status").copy()
  if not native.hasKey("outbox"): native["outbox"] = newJObject()
  let enabled = getBool(run["manifest"]["publication"], "enabled", true)
  let mode = common.getStr(native["campaign"], "publication", "native_with_central_index")
  if enabled and not explicit and not getBool(native, "auto_publish", true):
    native["publication"] = %*{"state": "pending", "reason_code": "manual_publication"}
    run["publication"] = %*{"status": "pending", "reason": "Automatic publication is disabled; use omnitest publish", "retryable": false}
    putRun(store, run)
    discard writeReports(root, run)
    return
  if enabled and mode == "native_with_central_index":
    var canPublish = true
    if common.getStr(node(native["outbox"], "export"), "state") != "sealed":
      native["outbox"]["export"] = %*{"state": "pending"}
      putRun(store, run)
      try:
        let response = callNativeAdapter(root, run, "export", 180)
        let data = response["data"]
        native["outbox"]["export"] = %*{"state": "sealed", "receipt": node(data, "export")}
        putRun(store, run)
      except NativeProtocolError as error:
        native["outbox"]["export"] = %*{"state": "pending", "reason_code": error.code}
        native["publication"] = %*{"state": "pending", "reason_code": error.code}
        putRun(store, run)
        canPublish = false
    if canPublish and common.getStr(node(native, "publication"), "state") != "published":
      native["outbox"]["publication"] = %*{"state": "pending"}
      putRun(store, run)
      try:
        let response = callNativeAdapter(root, run, "publish", 180)
        let published = node(response["data"], "publication")
        if common.getStr(published, "state") notin ["published", "pending", "disabled", "conflict", "blocked"]:
          raise newException(OmniError, "Native publication has no recognized receipt state")
        native["publication"] = published
        native["outbox"]["publication"] = published.copy()
        putRun(store, run)
      except NativeProtocolError as error:
        native["publication"] = %*{"state": "pending", "reason_code": error.code}
        native["outbox"]["publication"] = native["publication"].copy()
        putRun(store, run)
  else:
    native["publication"] = %*{"state": "disabled"}
    native["outbox"]["publication"] = %*{"state": "disabled"}
    putRun(store, run)
  # A pending native transport does not withhold the finished execution report.
  # Its later receipt is a separate immutable object under native-publications/.
  discard writeReports(root, run)
  run["publication"] = publishRun(root, run)
  putRun(store, run)
  native["central_index"] = publishNativeIndex(root, run)
  putRun(store, run)

proc nativePublicationPending*(run: JsonNode): bool =
  if not run.hasKey("native") or not getBool(run, "execution_complete"): return false
  if common.getStr(node(run, "publication"), "status") notin ["published", "disabled"]: return true
  if common.getStr(node(run["native"], "publication"), "state") notin ["published", "disabled"]: return true
  common.getStr(node(run["native"], "central_index"), "status") notin ["published", "disabled"]
