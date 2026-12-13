import std/[unittest, json, os, tempfiles, strtabs, strutils]
import omnitest/[common, manifest, environment]

proc simpleManifest(name = "example"): JsonNode =
  %*{"schema_version": 1, "name": name,
     "tests": [{"id": "check", "argv": ["python3", "-c", "pass"]}]}

proc configureSecretSource(root, path: string) =
  let config = loadConfig(root)
  config["secrets_file"] = %path
  saveConfig(root, config)

proc writeSecretFixture(path, contents: string) =
  writeFile(path, contents)
  setFilePermissions(path, {fpUserRead, fpUserWrite})

suite "manifest contracts":
  test "mixed suites retain explicit prepare dependencies":
    let m = validateManifest(%*{"schema_version": 1, "name": "mixed",
      "prepare": [{"id": "deps", "argv": ["python3", "-V"]}],
      "suites": [{"id": "python", "adapter": "pytest", "paths": ["tests"]},
                 {"id": "nim", "adapter": "nim", "paths": ["tests/*.nim"]}],
      "tests": [{"id": "integration", "argv": ["true"], "depends_on": ["python", "nim"]}]})
    check strings(m["suites"][0]["depends_on"]) == @["deps"]
    check initialUnits(m).len == 2
    check initialUnits(m)[0]["kind"].getStr == "prepare"

  test "invalid graphs, versions and cleanup never become runnable plans":
    var invalid: seq[JsonNode]
    var m = simpleManifest()
    m["schema_version"] = %3
    invalid.add(m)
    m = simpleManifest()
    m["tests"][0]["depends_on"] = %*["missing"]
    invalid.add(m)
    m = simpleManifest()
    m["tests"][0]["depends_on"] = %*["check"]
    invalid.add(m)
    m = simpleManifest()
    m["cleanup"] = %*{"paths": ["."]}
    invalid.add(m)
    m = simpleManifest()
    m["cleanup"] = %*{"paths": ["../outside"]}
    invalid.add(m)
    m = simpleManifest()
    m["cleanup"] = %*{"paths": [".git"]}
    invalid.add(m)
    m = simpleManifest()
    m["tests"][0]["timeout_seconds"] = %"60"
    invalid.add(m)
    m = simpleManifest()
    m["tests"][0]["max_attempts"] = %0
    invalid.add(m)
    m = simpleManifest()
    m["tests"][0]["timeuot_seconds"] = %60
    invalid.add(m)
    for candidate in invalid:
      expect OmniError: discard validateManifest(candidate)

  test "preparation cannot depend on a test or suite":
    let m = %*{"schema_version": 1, "name": "example",
      "prepare": [{"id": "deps", "argv": ["true"], "depends_on": ["check"]}],
      "tests": [{"id": "check", "argv": ["true"], "depends_on": []}]}
    expect OmniError: discard validateManifest(m)

suite "project environment isolation":
  test "redaction masks overlapping original spans and preserves normal fields":
    check redact("token=abcdefghi; state=passed", @["abcdef", "defghi"]) ==
      "token=[REDACTED]; state=passed"
    check redact("abcdefghi", @["defghi", "abcdef"]) == "[REDACTED]"
    check redact("token=abcdef; name=public", @["abc", "abcdef", "cde", ""]) ==
      "token=[REDACTED]; name=public"
    check redact("aaaaa", @["aaa"]) == "[REDACTED]"
    check redact("first=abc; second=xyz", @["abc", "xyz"]) ==
      "first=[REDACTED]; second=[REDACTED]"
    check redact("abc", @["abc", "REDACTED"]) == "[REDACTED]"
    check redact("name=public; state=passed", @["secret", ""]) ==
      "name=public; state=passed"
    check redact("normal", @[]) == "normal"
    check redact("", @["abc", ""]) == ""

  test "only declared values are imported and each project keeps its own key":
    let root = createTempDir("omnitest-env-", "")
    defer: removeDir(root)
    configureSecretSource(root, "")
    putEnv("OMNITEST_TEST_ALPHA", "alpha-private-fixture")
    putEnv("OMNITEST_TEST_BETA", "beta-private-fixture")
    putEnv("OMNITEST_UNDECLARED_SECRET", "never-inherit-fixture")
    defer:
      delEnv("OMNITEST_TEST_ALPHA")
      delEnv("OMNITEST_TEST_BETA")
      delEnv("OMNITEST_UNDECLARED_SECRET")
    var a = simpleManifest("alpha")
    a["environment"] = %*{"required": ["API_TOKEN"], "map": {"API_TOKEN": "OMNITEST_TEST_ALPHA"}}
    a = validateManifest(a)
    var b = simpleManifest("beta")
    b["environment"] = %*{"required": ["API_TOKEN"], "map": {"API_TOKEN": "OMNITEST_TEST_BETA"}}
    b = validateManifest(b)
    let pa = %*{"name": "alpha", "profile": "alpha"}
    let pb = %*{"name": "beta", "profile": "beta"}
    discard importEnvironment(root, pa, a)
    discard importEnvironment(root, pb, b)
    let ea = buildEnvironment(root, pa, a)
    let eb = buildEnvironment(root, pb, b)
    check ea["API_TOKEN"] == "alpha-private-fixture"
    check eb["API_TOKEN"] == "beta-private-fixture"
    check not ea.hasKey("OMNITEST_UNDECLARED_SECRET")
    check not ea.hasKey("OMNITEST_TEST_ALPHA")
    check ea["PYTHONDONTWRITEBYTECODE"] == "1"
    check checkEnvironment(root, pa, a)["ok"].getBool
    check "alpha-private-fixture" notin $checkEnvironment(root, pa, a)
    check redact("log alpha-private-fixture", secretValues(root, pa, a)) == "log [REDACTED]"
    check getFilePermissions(root / "profiles/alpha.json") == {fpUserRead, fpUserWrite}
    let version = profileVersion(root, "alpha")
    putEnv("OMNITEST_TEST_ALPHA", "alpha-updated-fixture")
    discard importEnvironment(root, pa, a)
    check profileVersion(root, "alpha") != version
    let absent = validateManifest(simpleManifest("alpha"))
    check not buildEnvironment(root, pa, absent).hasKey("API_TOKEN")

  test "missing key cannot fall back to another profile or process value":
    let root = createTempDir("omnitest-missing-", "")
    defer: removeDir(root)
    configureSecretSource(root, "")
    putEnv("OMNITEST_REQUIRED_SECRET", "ambient-unapproved-fixture")
    defer: delEnv("OMNITEST_REQUIRED_SECRET")
    var m = simpleManifest()
    m["environment"] = %*{"required": ["OMNITEST_REQUIRED_SECRET"]}
    m = validateManifest(m)
    let project = %*{"name": "example", "profile": "example"}
    check not checkEnvironment(root, project, m)["ok"].getBool
    expect OmniError: discard buildEnvironment(root, project, m)
    m["environment"]["profile"] = %"another-project"
    expect OmniError: discard buildEnvironment(root, project, m)

  test "effective environment detects drift and imported baseline survives a service restart":
    let root = createTempDir("omnitest-effective-env-", "")
    defer: removeDir(root)
    configureSecretSource(root, "")
    let originalPath = getEnv("PATH")
    putEnv("OMNITEST_TEST_MODE", "first")
    defer:
      putEnv("PATH", originalPath)
      delEnv("OMNITEST_TEST_MODE")
    var m = simpleManifest()
    m["environment"] = %*{"inherit": ["OMNITEST_TEST_MODE"]}
    m = validateManifest(m)
    let project = %*{"name": "example", "profile": "example"}
    let original = environmentFingerprint(root, project, m)
    putEnv("OMNITEST_TEST_MODE", "second")
    check environmentFingerprint(root, project, m) != original
    putEnv("OMNITEST_TEST_MODE", "first")
    putEnv("PATH", "/different/unimported/path")
    check environmentFingerprint(root, project, m) != original
    putEnv("PATH", originalPath)
    let imported = importEnvironment(root, project, m)
    check "PATH" in strings(imported["captured_base"])
    check "OMNITEST_TEST_MODE" in strings(imported["imported"])
    let captured = environmentFingerprint(root, project, m)
    let oldVersion = profileVersion(root, "example")
    putEnv("OMNITEST_TEST_MODE", "service-value")
    putEnv("PATH", "/service/path")
    check environmentFingerprint(root, project, m) == captured
    let effective = buildEnvironment(root, project, m)
    check effective["PATH"] == originalPath
    check effective["OMNITEST_TEST_MODE"] == "first"
    discard importEnvironment(root, project, m)
    check environmentFingerprint(root, project, m) != captured
    check profileVersion(root, "example") != oldVersion
    let unchanged = profileVersion(root, "example")
    discard importEnvironment(root, project, m)
    check profileVersion(root, "example") == unchanged

  test "yek sections isolate projects and override existing layers and mapped targets":
    let root = createTempDir("omnitest-yek-env-", "")
    defer: removeDir(root)
    let source = root / "fixture.yek"
    configureSecretSource(root, source)
    writeSecretFixture(source,
      "[alpha]\nopenai_api_key=yek-alpha-openai-fixture\n" &
      "OLLAMA_API_KEY=yek-alpha-ollama-fixture\nYEK_EXTRA=yek-alpha-extra-fixture\n" &
      "OMNITEST_TEST_YEK_LAYER=yek-layer-fixture\n" &
      "[beta]\nOPENAI_API_KEY=yek-beta-openai-fixture\n" &
      "OLLAMA_API_KEY=yek-beta-ollama-fixture\nBETA_ONLY=yek-beta-only-fixture\n")
    putEnv("OMNITEST_TEST_YEK_LAYER", "shell-layer-fixture")
    defer: delEnv("OMNITEST_TEST_YEK_LAYER")
    # The remote manifest name cannot choose the section: the local project is alpha.
    var a = simpleManifest("beta")
    a["environment"] = %*{"required": ["OPENAI_API_KEY", "API_TOKEN"],
      "inherit": ["OMNITEST_TEST_YEK_LAYER"],
      "map": {"API_TOKEN": "openai_api_key"},
      "values": {"OPENAI_API_KEY": "manifest-openai-fixture",
                 "OMNITEST_TEST_YEK_LAYER": "manifest-layer-fixture", "MODE": "fast"}}
    a = validateManifest(a)
    let b = validateManifest(simpleManifest("beta"))
    let pa = %*{"name": "alpha", "profile": "alpha"}
    let pb = %*{"name": "beta", "profile": "beta"}
    writeJson(root / "profiles/alpha.json", %*{"version": "fixture", "variables": {
      "OPENAI_API_KEY": "profile-openai-fixture", "API_TOKEN": "profile-token-fixture",
      "OMNITEST_TEST_YEK_LAYER": "profile-layer-fixture"}})
    let snap = snapshotEnvironment(root, pa, a)
    let eb = buildEnvironment(root, pb, b)
    check snap.env["OPENAI_API_KEY"] == "yek-alpha-openai-fixture"
    check snap.env["API_TOKEN"] == "yek-alpha-openai-fixture"
    check snap.env["OLLAMA_API_KEY"] == "yek-alpha-ollama-fixture"
    check snap.env["OMNITEST_TEST_YEK_LAYER"] == "yek-layer-fixture"
    check snap.env["MODE"] == "fast"
    check not snap.env.hasKey("BETA_ONLY")
    check eb["OPENAI_API_KEY"] == "yek-beta-openai-fixture"
    check eb["OLLAMA_API_KEY"] == "yek-beta-ollama-fixture"
    check eb["BETA_ONLY"] == "yek-beta-only-fixture"
    check not eb.hasKey("YEK_EXTRA")
    check not eb.hasKey("API_TOKEN")
    let checked = checkEnvironment(root, pa, a)
    check checked["ok"].getBool
    check checked["secrets_source"]["path"].getStr == source
    check checked["secrets_source"]["status"].getStr == "matched"
    check checked["secrets_source"]["section"].getStr == "alpha"
    check "YEK_EXTRA" in strings(checked["present"])
    check "OLLAMA_API_KEY" in strings(checked["present"])
    check "OPENAI_API_KEY" in strings(checked["secrets_source"]["available"])
    for value in ["yek-alpha-openai-fixture", "yek-alpha-ollama-fixture",
                  "yek-alpha-extra-fixture", "yek-layer-fixture"]:
      check value in snap.secrets
      check value notin $checked
      check value notin readFile(root / "profiles/alpha.json")
    check "yek-beta-only-fixture" notin snap.secrets
    check redact("key yek-alpha-extra-fixture", snap.secrets) == "key [REDACTED]"
    check secretsFingerprint(snap.secrets) == secretsFingerprint(secretValues(root, pa, a))
    check environmentFingerprint(snap.env) notin $checked
    check secretsFingerprint(snap.secrets) notin $checked
    a["environment"]["profile"] = %"beta"
    expect OmniError: discard snapshotEnvironment(root, pa, a)

  test "yek fingerprints track only selected values and retain the captured snapshot":
    let root = createTempDir("omnitest-yek-rotation-", "")
    defer: removeDir(root)
    let source = root / "fixture.yek"
    configureSecretSource(root, source)
    let m = validateManifest(simpleManifest("alpha"))
    let project = %*{"name": "alpha", "profile": "alpha"}
    writeSecretFixture(source, "[alpha]\nOPENAI_API_KEY=first-alpha-fixture\n" &
      "[beta]\nOPENAI_API_KEY=first-beta-fixture\n")
    let captured = snapshotEnvironment(root, project, m)
    let originalEnv = environmentFingerprint(captured.env)
    let originalSecrets = secretsFingerprint(captured.secrets)
    check environmentFingerprint(root, project, m) == originalEnv
    check profileVersion(root, "alpha") == "absent"
    let originalPath = getEnv("PATH")
    defer: putEnv("PATH", originalPath)
    putEnv("PATH", originalPath & ":/omnitest-fixture-only")
    let changedPath = snapshotEnvironment(root, project, m)
    check environmentFingerprint(changedPath.env) != originalEnv
    check secretsFingerprint(changedPath.secrets) == originalSecrets
    putEnv("PATH", originalPath)
    writeSecretFixture(source, "[alpha]\nOPENAI_API_KEY=first-alpha-fixture\n" &
      "[beta]\nOPENAI_API_KEY=changed-beta-fixture\n")
    let otherChanged = snapshotEnvironment(root, project, m)
    check environmentFingerprint(otherChanged.env) == originalEnv
    check secretsFingerprint(otherChanged.secrets) == originalSecrets
    writeSecretFixture(source, "[alpha]\nOPENAI_API_KEY=rotated-alpha-fixture\n" &
      "[beta]\nOPENAI_API_KEY=changed-beta-fixture\n")
    let rotated = snapshotEnvironment(root, project, m)
    check environmentFingerprint(rotated.env) != originalEnv
    check secretsFingerprint(rotated.secrets) != originalSecrets
    check environmentFingerprint(captured.env) == originalEnv
    check secretsFingerprint(captured.secrets) == originalSecrets
    check captured.env["OPENAI_API_KEY"] == "first-alpha-fixture"
    check "rotated-alpha-fixture" notin captured.secrets
    check not fileExists(root / "profiles/alpha.json")
    check secretsFingerprint(@["b", "a", "a", ""]) == secretsFingerprint(@["a", "b"])

  test "declared shell import never copies the automatic yek source into profiles":
    let root = createTempDir("omnitest-yek-import-", "")
    defer: removeDir(root)
    let source = root / "fixture.yek"
    configureSecretSource(root, source)
    let sourceText = "[alpha]\nOPENAI_API_KEY=only-in-yek-openai-fixture\n" &
      "OLLAMA_API_KEY=only-in-yek-ollama-fixture\n"
    writeSecretFixture(source, sourceText)
    putEnv("OMNITEST_TEST_YEK_SHELL_INPUT", "declared-shell-fixture")
    defer: delEnv("OMNITEST_TEST_YEK_SHELL_INPUT")
    var m = simpleManifest("alpha")
    m["environment"] = %*{"required": ["SHELL_TOKEN"],
      "map": {"SHELL_TOKEN": "OMNITEST_TEST_YEK_SHELL_INPUT"}}
    m = validateManifest(m)
    let project = %*{"name": "alpha", "profile": "alpha"}
    let nonStrict = snapshotEnvironment(root, project, m, false)
    check nonStrict.env["OPENAI_API_KEY"] == "only-in-yek-openai-fixture"
    check not fileExists(root / "profiles/alpha.json")
    let imported = importEnvironment(root, project, m)
    check strings(imported["imported"]) == @["SHELL_TOKEN"]
    let profile = readJson(root / "profiles/alpha.json")
    check profile["variables"]["SHELL_TOKEN"].getStr == "declared-shell-fixture"
    check not profile["variables"].hasKey("OPENAI_API_KEY")
    check not profile["variables"].hasKey("OLLAMA_API_KEY")
    let checked = checkEnvironment(root, project, m)
    check checked["ok"].getBool
    for value in ["only-in-yek-openai-fixture", "only-in-yek-ollama-fixture"]:
      check value notin $profile
      check value notin $imported
      check value notin $checked
      check value notin readFile(root / "config.json")
    check readFile(source) == sourceText
    for _, path in walkDir(root / "profiles"):
      check path == root / "profiles/alpha.json"

suite "language adapters":
  test "Nim suite emits independent compilation units outside the checkout":
    let fixture = createTempDir("omnitest-nim-suite-", "")
    defer: removeDir(fixture)
    createDir(fixture / "project/tests/nested")
    writeFile(fixture / "project/tests/test_one.nim", "doAssert 1 + 1 == 2\n")
    writeFile(fixture / "project/tests/nested/test_two.nim", "doAssert true\n")
    let m = validateManifest(%*{"schema_version": 1, "name": "nimfixture",
      "suites": [{"id": "nim", "adapter": "nim", "paths": ["tests/**/*.nim"]}]})
    let units = expandSuite(m["suites"][0], fixture / "project", newStringTable(modeCaseSensitive), fixture / "run")
    check units.len == 2
    check units[0]["id"].getStr != units[1]["id"].getStr
    check units[0]["suite_id"].getStr == "nim"
    check ("--out:" & fixture / "run") in strings(units[0]["argv"]).join(" ")
    check not dirExists(fixture / "project/nimcache")

  test "empty suite is an error rather than a passing campaign":
    let fixture = createTempDir("omnitest-empty-suite-", "")
    defer: removeDir(fixture)
    createDir(fixture / "project/tests")
    let m = validateManifest(%*{"schema_version": 1, "name": "empty",
      "suites": [{"id": "nim", "adapter": "nim", "paths": ["tests/*.nim"]}]})
    expect OmniError:
      discard expandSuite(m["suites"][0], fixture / "project", newStringTable(modeCaseSensitive), fixture / "run")

  test "pytest cases run independently even with a parent configuration and nested cwd":
    let available = runCmd(@["python3", "-c", "import pytest"])
    if available.code != 0:
      skip()
    else:
      let fixture = createTempDir("omnitest-pytest-suite-", "")
      defer: removeDir(fixture)
      configureSecretSource(fixture / "state", "")
      createDir(fixture / "project/python/tests")
      writeFile(fixture / "project/pyproject.toml", "[tool.pytest.ini_options]\ntestpaths = [\"python/tests\"]\n")
      writeFile(fixture / "project/python/tests/test_cases.py",
        "import pytest\n@pytest.mark.parametrize('value', [1, 2])\ndef test_value(value):\n    assert value in (1, 2)\n")
      let m = validateManifest(%*{"schema_version": 1, "name": "pythonfixture",
        "environment": {"inherit": ["PYTHONPATH"]},
        "suites": [{"id": "python", "adapter": "pytest", "cwd": "python", "paths": ["tests"]}]})
      let env = buildEnvironment(fixture / "state", %*{"name": "pythonfixture"}, m)
      let units = expandSuite(m["suites"][0], fixture / "project", env, fixture / "run")
      check units.len == 2
      for unit in units:
        let response = runCmd(strings(unit["argv"]), fixture / "project/python", env)
        check response.code == 0
      check not dirExists(fixture / "project/.pytest_cache")
      check not dirExists(fixture / "project/python/tests/__pycache__")
      writeFile(fixture / "project/python/tests/test_broken.py", "def broken(:\n")
      expect OmniError:
        discard expandSuite(m["suites"][0], fixture / "project", env, fixture / "run-broken")
