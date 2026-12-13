import std/[unittest, json, strutils]
import omnitest/[common, native_projection]

suite "Public native results":
  test "qualified execution retains failed business results and unknown cache measurements":
    let status = %*{"execution": {"state": "completed", "complete": true, "resumable": false},
      "harness": {"qualified": true, "source_clean": true, "invalid_harness": false},
      "results": {"counts": {"passed": 31, "failed": 1, "blocked": 0}, "cached_input_tokens": nil},
      "budget": {"providers": {"openai": {"accounted_usd_micros": 700,
        "known_cost_usd_micros": 500, "holds_usd_micros": 200}}}}
    let projected = nativeResultProjection(status)
    check projected["harness"]["qualified"].getBool
    check projected["results"]["counts"]["failed"].getInt == 1
    check projected["results"]["cached_input_tokens"].kind == JNull
    check projected["budget"]["providers"]["openai"]["holds_usd_micros"].getInt == 200
    check projected["budget"]["providers"]["openai"]["known_cost_usd_micros"].getInt == 500

  test "private paths, raw text, provider accounts and credentials are excluded":
    let status = %*{"execution": {"state": "running", "complete": false,
        "argv": ["private-value"], "repository": "/private-value"},
      "harness": {"qualified": false, "error": "private-value"},
      "results": {"counts": {"passed": 1, "private-value": 99}, "raw_response": "private-value"},
      "budget": {"providers": {"openai": {"api_key": "private-value"}, "private-value": {"limit": 99}}},
      "environment": {"OPENAI_API_KEY": "private-value"}, "logs": "private-value"}
    check "private-value" notin $nativeResultProjection(status)
    let receipt = publicationReceiptProjection(%*{"state": "published", "raw": "private-value",
      "path": "campaigns/native-one/", "commit": repeat('a', 40), "branch": "qa/live-campaigns",
      "files": {"report.json": repeat('b', 64), ".yek": "private-value"}})
    check common.getStr(receipt, "path") == "campaigns/native-one"
    check "private-value" notin $receipt

  test "publication updates do not alter the sealed execution projection":
    let original = %*{"execution": {"state": "completed", "complete": true},
      "harness": {"qualified": true}, "results": {"counts": {"passed": 1, "failed": 1}}}
    let run = %*{"source_repository": "https://github.com/owner/project.git", "native": {
      "adapter": "fixture", "campaign": {"id": "context", "request_id": "request-one"},
      "native_campaign_id": "native-one", "source_sha": repeat('a', 40),
      "plan_sha256": repeat('b', 64), "status": original, "report_status": original.copy(),
      "publication": {"state": "pending"}}}
    let sealed = nativeProjection(run, false)
    run["native"]["publication"] = %*{"state": "published", "receipt": {
      "commit": repeat('c', 40), "path": "campaigns/native-one/", "branch": "qa/live-campaigns"}}
    check nativeProjection(run, false) == sealed
    let observed = nativeProjection(run)
    check observed["publication"]["state"].getStr == "published"
    check observed["publication"]["receipt"]["url"].getStr ==
      "https://github.com/owner/project/tree/" & repeat('c', 40) & "/campaigns/native-one"
