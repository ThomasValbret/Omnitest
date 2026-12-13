import std/[unittest, json, os, strutils, tempfiles, strtabs]
import posix
import omnitest/[common, campaign_protocol]

proc request(operation = "status", planned = true): JsonNode =
  result = %*{"protocol": NativeProtocol, "operation": operation,
    "adapter": "fixture", "request_id": "request-one", "run_id": "run-one",
    "source_sha": repeat('a', 40)}
  if planned:
    result["native_campaign_id"] = %"native-one"
    result["plan_sha256"] = %repeat('b', 64)
  if operation notin ["describe", "status"]: result["idempotency_key"] = %"run-one:plan:0"

proc response(input: JsonNode): JsonNode =
  result = parseJson($input)
  result["ok"] = %true
  result["data"] = newJObject()

suite "Native campaign protocol boundaries":
  test "known protocol preserves structured outcomes without interpreting exit status":
    let input = request()
    let answer = response(input)
    answer["data"] = %*{"status": {"harness": {"qualified": true},
      "results": {"counts": {"passed": 2, "failed": 1}}}}
    let checked = validateNativeResponse(input, answer)
    check checked["data"]["status"]["harness"]["qualified"].getBool
    check checked["data"]["status"]["results"]["counts"]["failed"].getInt == 1

  test "unknown protocol and missing boolean outcome fail closed":
    let input = request()
    let answer = response(input)
    answer["protocol"] = %"omnitest-native-campaign/999"
    expect NativeProtocolError: discard validateNativeResponse(input, answer)
    answer["protocol"] = %NativeProtocol
    answer["ok"] = %"true"
    expect NativeProtocolError: discard validateNativeResponse(input, answer)

  test "response cannot cross transport, run, source or plan identities":
    let input = request()
    for key in ["request_id", "run_id", "adapter", "native_campaign_id", "source_sha", "plan_sha256"]:
      let answer = response(input)
      answer[key] = %"different"
      expect NativeProtocolError: discard validateNativeResponse(input, answer)

  test "initial adoption requires valid identities then freezes its historical source":
    let input = request("plan", false)
    let answer = response(input)
    answer["native_campaign_id"] = %"historical-one"
    answer["source_sha"] = %repeat('c', 40)
    answer["plan_sha256"] = %repeat('d', 64)
    check common.getStr(validateNativeResponse(input, answer), "source_sha") == repeat('c', 40)
    answer["plan_sha256"] = %"not-a-digest"
    expect NativeProtocolError: discard validateNativeResponse(input, answer)

  test "mutating replies must acknowledge the stable idempotency key":
    let input = request("resume")
    let answer = response(input)
    answer["idempotency_key"] = %"another-launch"
    expect NativeProtocolError: discard validateNativeResponse(input, answer)

  test "adapter exception content and unknown error codes never escape":
    let input = request()
    let answer = response(input)
    answer["ok"] = %false
    answer["error"] = %*{"code": "private_secret_value", "message": "secret-from-another-project", "retryable": false}
    try:
      discard validateNativeResponse(input, answer)
      check false
    except NativeProtocolError as error:
      check error.code == "adapter_refused"
      check "private_secret_value" notin error.msg
      check "secret-from-another-project" notin error.msg

  test "control environment excludes provider keys and unrelated inherited credentials":
    let name = "OPENAI_API_KEY"
    let had = existsEnv(name)
    let previous = getEnv(name)
    putEnv(name, "never-forward-this-value")
    try:
      let controlled = nativeProtocolEnvironment()
      check not controlled.hasKey(name)
      check controlled.hasKey("PATH")
    finally:
      if had: putEnv(name, previous)
      else: delEnv(name)

  test "malformed and nonregular receipts are preserved and never block reads":
    let directory = createTempDir("omnitest-protocol-", "")
    defer: removeDir(directory)
    let broken = directory / "broken.json"
    writeFile(broken, "{private-malformed-data")
    expect NativeProtocolError: discard readProtocolJson(broken)
    check readFile(broken) == "{private-malformed-data"
    let fifo = directory / "response.pipe"
    check mkfifo(fifo.cstring, Mode(0o600)) == 0
    expect NativeProtocolError: discard readProtocolJson(fifo)
    expect NativeProtocolError: discard readProtocolJson(directory)
