import std/[unittest, json, os, tempfiles, strtabs, strutils]
import omnitest/[common, manifest, native_bindings, environment, diagnostics, yek]

proc nativeManifest(): JsonNode =
  %*{"schema_version": 2, "name": "nimagent", "default_campaign": "context-comparison",
    "campaigns": [{"id": "context-comparison", "request_id": "nimagent-context-2026-12-13",
      "driver": "native_campaign", "adapter": "nimagent", "protocol": "omnitest-native-campaign/1",
      "backend": "tmux", "parameters": {"campaign_version": "context", "request_seconds": 120,
        "repetitions": 2}, "bindings": {"financial_parent": "parent", "offline_evidence": "offline",
        "credentials": "keys", "authorization": "approved", "budget_allowance": "allowance"},
      "recovery": "native", "publication": "native_with_central_index"}]}

proc bindingConfiguration(base: string): JsonNode =
  %*{"schema_version": 1, "project": "nimagent", "bindings": {
    "parent": {"kind": "path", "path": base / "historical-parent"},
    "offline": {"kind": "path", "path": base / "historical-offline"},
    "keys": {"kind": "credentials", "key_file": base / "fixture.yek", "section": "NimAgentLibrary",
      "allow_shared_key_file": true},
    "approved": {"kind": "authorization", "path": base / "authorization.json"},
    "allowance": {"kind": "budget_allowance", "id": "openai-eur5-2026-12-13"}}}

proc errorMessage(body: proc()): string =
  try: body()
  except OmniError as error: return error.msg

suite "native campaign manifests":
  test "v2 selects a native campaign without disguising it as a test unit":
    let parsed = validateManifest(nativeManifest())
    check isNativeManifest(parsed)
    check initialUnits(parsed).len == 0
    check parsed["tests"].len == 0
    let campaign = selectedNativeCampaign(parsed)
    check campaign["driver"].getStr == "native_campaign"
    check campaign["request_id"].getStr == "nimagent-context-2026-12-13"
    check strings(campaign["adapter_argv"]) == @["python3", "scripts/qa/omnitest_native.py"]
    check campaign["parameters"]["campaign_version"].getStr == "context"
    check not campaign.hasKey("replayable")
    campaign["parameters"]["repetitions"] = %99
    check selectedNativeCampaign(parsed)["parameters"]["repetitions"].getInt == 2
    expect OmniError: discard selectedNativeCampaign(parsed, "unknown")

  test "v1 behavior and strictness remain unchanged and v2 can keep classic units":
    let source = %*{"schema_version": 1, "name": "classic",
      "tests": [{"id": "test", "argv": ["true"]}]}
    let v1 = validateManifest(source)
    check not isNativeManifest(v1)
    check initialUnits(v1).len == 1
    check initialUnits(v1)[0]["replayable"].getBool
    check not v1.hasKey("campaigns")
    let badV1 = source.copy()
    badV1["campaigns"] = nativeManifest()["campaigns"]
    expect OmniError: discard validateManifest(badV1)
    source["schema_version"] = %2
    let v2 = validateManifest(source)
    check not isNativeManifest(v2)
    check initialUnits(v2).len == 1
    expect OmniError: discard selectedNativeCampaign(v2)

  test "native schema rejects unknown modes, replay fields and inline binding values":
    var cases: seq[JsonNode]
    for (field, value) in [("driver", "command"), ("protocol", "other/9"), ("backend", "process"),
                         ("recovery", "retry"), ("publication", "guessed")]:
      let candidate = nativeManifest()
      candidate["campaigns"][0][field] = %value
      cases.add candidate
    var candidate = nativeManifest()
    candidate["campaigns"][0]["replayable"] = %true
    cases.add candidate
    candidate = nativeManifest()
    candidate["campaigns"][0]["parameters"] = newJArray()
    cases.add candidate
    candidate = nativeManifest()
    candidate["campaigns"][0]["bindings"]["credentials"] = %*{"key_file": "/remote/path"}
    cases.add candidate
    candidate = nativeManifest()
    candidate["campaigns"][0]["adapter_argv"] = newJArray()
    cases.add candidate
    candidate = nativeManifest()
    candidate["campaigns"][0]["adapter"] = %"unknown-adapter"
    cases.add candidate
    candidate = nativeManifest()
    candidate["default_campaign"] = %"missing"
    cases.add candidate
    candidate = nativeManifest()
    candidate.delete("default_campaign")
    cases.add candidate
    candidate = nativeManifest()
    candidate["campaigns"].add(candidate["campaigns"][0].copy())
    cases.add candidate
    candidate = nativeManifest()
    let duplicateRequest = candidate["campaigns"][0].copy()
    duplicateRequest["id"] = %"another-id"
    candidate["campaigns"].add(duplicateRequest)
    cases.add candidate
    for item in cases:
      expect OmniError: discard validateManifest(item)

  test "an explicit generic bridge can declare no automatic recovery or native publication":
    let source = nativeManifest()
    source["campaigns"][0]["adapter"] = %"fixture"
    source["campaigns"][0]["adapter_argv"] = %*["fixture-bridge", "--protocol-mode"]
    source["campaigns"][0]["bindings"] = newJObject()
    source["campaigns"][0]["recovery"] = %"none"
    source["campaigns"][0]["publication"] = %"central_only"
    let campaign = selectedNativeCampaign(validateManifest(source))
    check campaign["recovery"].getStr == "none"
    check campaign["publication"].getStr == "central_only"
    check strings(campaign["adapter_argv"])[0] == "fixture-bridge"

  test "documented argv, Nim, pytest and NimAgent examples use validated real schemas":
    let examples = parentDir(parentDir(currentSourcePath())) / "examples"
    let argv = loadManifest(examples / "argv.omnitest.json")
    check argv["schema_version"].getInt == 1
    check argv["tests"].len == 1
    check strings(argv["tests"][0]["argv"])[0..2] == @["python3", "-m", "unittest"]
    let nim = loadManifest(examples / "nim.omnitest.json")
    check nim["schema_version"].getInt == 1
    check nim["suites"][0]["adapter"].getStr == "nim"
    let python = loadManifest(examples / "python.omnitest.json")
    check python["schema_version"].getInt == 1
    check python["suites"][0]["adapter"].getStr == "pytest"
    let native = loadManifest(examples / "nimagent.omnitest.json")
    let campaign = selectedNativeCampaign(native)
    check native["schema_version"].getInt == 2
    check initialUnits(native).len == 0
    check campaign["adapter"].getStr == "nimagent"
    check strings(campaign["adapter_argv"]) == @["python3", "scripts/qa/omnitest_native.py"]
    check campaign["parameters"] == %*{"campaign_version": "context", "request_seconds": 120,
      "repetitions": 2}
    check campaign["bindings"]["authorization"].kind == JString
    check campaign["bindings"]["credentials"].kind == JString
    check campaign["recovery"].getStr == "native"

suite "local native binding references":
  test "explicit configuration binds the existing local identity without reading referenced data":
    let base = createTempDir("omnitest-native-bindings-", "")
    defer: removeDir(base)
    let root = base / "state"
    let project = %*{"name": "NimAgentLibrary", "profile": "NimAgentLibrary", "path": base / "arbitrary-checkout"}
    let source = base / "bindings-input.json"
    writeJson(source, bindingConfiguration(base))
    let metadata = configureNativeBindings(root, project, source)
    check metadata["project"].getStr == "NimAgentLibrary"
    let destination = nativeBindingsPath(root, project)
    check getFilePermissions(destination) == {fpUserRead, fpUserWrite}
    check readJson(destination)["project"].getStr == "NimAgentLibrary"
    let resolved = loadNativeBindings(root, project, selectedNativeCampaign(validateManifest(nativeManifest())))
    check resolved.len == 5
    check resolved["credentials"]["section"].getStr == "nimagent"
    check resolved["credentials"]["key_file"].getStr == base / "fixture.yek"
    check resolved["credentials"]["allow_shared_key_file"].getBool
    check resolved["authorization"]["kind"].getStr == "authorization"
    check resolved["budget_allowance"]["id"].getStr == "openai-eur5-2026-12-13"
    # Configuration stores references, without manufacturing evidence, keys or approval.
    check not fileExists(base / "fixture.yek")
    check not fileExists(base / "authorization.json")
    check not dirExists(base / "historical-parent")
    check not dirExists(base / "historical-offline")

  test "wrong owner, section, inline credentials or missing roles cannot replace valid bindings":
    let base = createTempDir("omnitest-native-bindings-invalid-", "")
    defer: removeDir(base)
    let root = base / "state"
    let project = %*{"name": "NimAgentLibrary", "profile": "NimAgentLibrary"}
    let source = base / "input.json"
    writeJson(source, bindingConfiguration(base))
    discard configureNativeBindings(root, project, source)
    let before = readFile(nativeBindingsPath(root, project))
    var invalid: seq[JsonNode]
    var candidate = bindingConfiguration(base)
    candidate["project"] = %"another-project"
    invalid.add candidate
    candidate = bindingConfiguration(base)
    candidate["bindings"]["keys"]["section"] = %"another-project"
    invalid.add candidate
    candidate = bindingConfiguration(base)
    candidate["bindings"]["keys"]["key"] = %"fixture-value-never-echo"
    invalid.add candidate
    candidate = bindingConfiguration(base)
    candidate["bindings"]["keys"]["allow_shared_key_file"] = %"true"
    invalid.add candidate
    candidate = bindingConfiguration(base)
    candidate["bindings"]["parent"]["path"] = %"relative/parent"
    invalid.add candidate
    for item in invalid:
      writeJson(source, item)
      let message = errorMessage(proc() = discard configureNativeBindings(root, project, source))
      check message.len > 0
      check "fixture-value-never-echo" notin message
      check readFile(nativeBindingsPath(root, project)) == before
    let campaign = selectedNativeCampaign(validateManifest(nativeManifest()))
    campaign["bindings"]["financial_parent"] = %"unknown"
    expect OmniError: discard loadNativeBindings(root, project, campaign)
    campaign["bindings"].delete("financial_parent")
    expect OmniError: discard loadNativeBindings(root, project, campaign)

suite "delegated native environments":
  test "control and diagnostics never parse shared keys or read credential profiles":
    let base = createTempDir("omnitest-native-env-", "")
    defer: removeDir(base)
    let root = base / "state"
    let project = %*{"name": "NimAgentLibrary", "profile": "NimAgentLibrary", "path": base / "checkout"}
    let source = base / "bindings.json"
    writeJson(source, bindingConfiguration(base))
    discard configureNativeBindings(root, project, source)
    let keyPath = base / "fixture.yek"
    let historical = "NimAgent:\nOPENAI_API_KEY=fixture-native-openai\n\n" &
      "# AnotherProject\nOPENAI_API_KEY=fixture-other-project\n"
    writeFile(keyPath, historical)
    setFilePermissions(keyPath, {fpUserRead, fpUserWrite, fpGroupRead})
    let originalPermissions = getFilePermissions(keyPath)
    writeFile(root / "profiles/NimAgentLibrary.json", "invalid profile JSON must not be read")
    let config = loadConfig(root)
    config["secrets_file"] = %keyPath
    saveConfig(root, config)
    putEnv("OMNITEST_NATIVE_AMBIENT_FIXTURE", "fixture-ambient-secret")
    defer: delEnv("OMNITEST_NATIVE_AMBIENT_FIXTURE")
    let input = nativeManifest()
    input["environment"] = %*{"required": ["OPENAI_API_KEY"],
      "inherit": ["OMNITEST_NATIVE_AMBIENT_FIXTURE"],
      "values": {"OPENAI_API_KEY": "fixture-remote-secret"},
      "map": {"OPENAI_API_KEY": "OMNITEST_NATIVE_AMBIENT_FIXTURE"}}
    let parsed = validateManifest(input)
    let control = nativeControlEnvironment(root, project, parsed)
    check control.hasKey("PATH")
    check control["PYTHONDONTWRITEBYTECODE"] == "1"
    check not control.hasKey("OPENAI_API_KEY")
    check not control.hasKey("OLLAMA_API_KEY")
    check not control.hasKey("NIMAGENT_OPENAI_API_KEY")
    check not control.hasKey("OMNITEST_NATIVE_AMBIENT_FIXTURE")
    check diagnosticSecrets(root, project, parsed).len == 0
    let report = inspectEnvironment(root, project, parsed, %*{"status": "ready"})
    check report["ok"].getBool
    check report["secrets_source"]["status"].getStr == "delegated"
    check report["secrets_source"]["file_status"].getStr == "available"
    check not report["secrets_source"]["values_loaded"].getBool
    check not report["credentials_checked"].getBool
    check not report["requirements_checked"].getBool
    for value in ["fixture-native-openai", "fixture-other-project", "fixture-ambient-secret", "fixture-remote-secret"]:
      check value notin $report
      check value notin readFile(nativeBindingsPath(root, project))
    check readFile(keyPath) == historical
    check getFilePermissions(keyPath) == originalPermissions
    let original = environmentFingerprint(control)
    writeFile(keyPath, "rotated content remains delegated to the native reader\n")
    setFilePermissions(keyPath, {fpUserRead, fpUserWrite})
    check environmentFingerprint(nativeControlEnvironment(root, project, parsed)) == original
    expect OmniError: discard parseYek(historical, "nimagent")
    parsed["environment"]["profile"] = %"another-project"
    expect OmniError: discard nativeControlEnvironment(root, project, parsed)
