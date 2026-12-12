import std/[unittest, json, os, tempfiles, strtabs, strutils]
import omnitest/[common, manifest, environment]

proc simpleManifest(name = "example"): JsonNode =
  %*{"schema_version": 1, "name": name,
     "tests": [{"id": "check", "argv": ["python3", "-c", "pass"]}]}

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
    m["schema_version"] = %2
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
