import std/[unittest, json, os, tempfiles, strutils]
import posix
import omnitest/common

proc failure(body: proc()): string =
  try:
    body()
  except OmniError as error:
    return error.msg

proc invalidConfigurations(): seq[tuple[value: JsonNode, field: string]] =
  result = @[
    (newJNull(), "JSON object"),
    (%*["fixture-private-value"], "JSON object"),
    (%*{"roots": "fixture-private-value"}, "roots"),
    (%*{"roots": ["valid", 7]}, "roots"),
    (%*{"roots": [""]}, "roots"),
    (%*{"roots": ["  "]}, "roots"),
    (%*{"roots": ["fixture-private-value\u0000tail"]}, "roots"),
    (%*{"results_repository": {"token": "fixture-private-value"}}, "results_repository"),
    (%*{"results_branch": []}, "results_branch"),
    (%*{"results_branch": ""}, "results_branch"),
    (%*{"secrets_file": 123}, "secrets_file"),
    (%*{"secrets_file": "fixture-private-value\u0000tail"}, "secrets_file"),
    (%*{"auto_publish": "fixture-private-value"}, "auto_publish"),
    (%*{"scan_seconds": "fixture-private-value"}, "scan_seconds"),
    (%*{"scan_seconds": true}, "scan_seconds"),
    (%*{"scan_seconds": 1.5}, "scan_seconds"),
    (%*{"scan_seconds": 0}, "scan_seconds"),
    (%*{"scan_seconds": -1}, "scan_seconds"),
    (%*{"scan_seconds": high(int)}, "scan_seconds"),
    (%*{"max_parallelism": 0}, "max_parallelism"),
    (%*{"max_parallelism": 65}, "max_parallelism"),
    (%*{"max_parallelism": "fixture-private-value"}, "max_parallelism"),
    (%*{"max_model_parallelism": 0}, "max_model_parallelism"),
    (%*{"max_model_parallelism": 65}, "max_model_parallelism"),
    (%*{"max_model_parallelism": "fixture-private-value"}, "max_model_parallelism"),
    (%*{"resource_limits": "fixture-private-value"}, "resource_limits"),
    (%*{"resource_limits": {"bad/name": 4}}, "resource_limits"),
    (%*{"resource_limits": {"valid": 0}}, "resource_limits"),
    (%*{"resource_limits": {"valid": 65}}, "resource_limits"),
    (%*{"resource_limits": {"valid": true}}, "resource_limits")
  ]

suite "configuration resilience":
  test "missing configuration returns complete defaults without writing a file":
    let root = createTempDir("omnitest-config-new-", "")
    defer: removeDir(root)
    let config = loadConfig(root)
    check strings(config["roots"]) == @[defaultWorkRoot()]
    check config["results_repository"].getStr == ""
    check config["results_branch"].getStr == "results"
    check config["scan_seconds"].getInt == 15
    check config["max_parallelism"].getInt == 64
    check config["max_model_parallelism"].getInt == 10
    check config["resource_limits"] == newJObject()
    check config["auto_publish"].getBool
    check config["secrets_file"].getStr == "/home/work/.sec/.yek"
    check not fileExists(root / "config.json")

  test "legacy partial configuration gains missing fields in memory and preserves extensions":
    let root = createTempDir("omnitest-config-legacy-", "")
    defer: removeDir(root)
    let original = "{\"roots\":[\"/fixture/work\"],\"scan_seconds\":27," &
      "\"custom_metadata\":{\"nested\":[1,true,\"keep-me\"]}}\n"
    writeFile(root / "config.json", original)
    let config = loadConfig(root)
    check strings(config["roots"]) == @["/fixture/work"]
    check config["scan_seconds"].getInt == 27
    check config["secrets_file"].getStr == "/home/work/.sec/.yek"
    check config["results_branch"].getStr == "results"
    check config["auto_publish"].getBool
    check config["resource_limits"] == newJObject()
    check config["custom_metadata"] == %*{"nested": [1, true, "keep-me"]}
    check readFile(root / "config.json") == original

  test "legacy cap is not relaxed and model cap persists independently":
    let root = createTempDir("omnitest-config-model-", "")
    defer: removeDir(root)
    let original = "{\"max_parallelism\":3}\n"
    writeFile(root / "config.json",original)
    let config = loadConfig(root)
    check config["max_model_parallelism"].getInt == 3
    check readFile(root / "config.json") == original
    config["max_parallelism"] = %12
    saveConfig(root,config)
    check loadConfig(root)["max_model_parallelism"].getInt == 3

  test "explicit empty choices and false remain unchanged across validated saves":
    let root = createTempDir("omnitest-config-explicit-", "")
    defer: removeDir(root)
    let config = %*{"roots": [], "secrets_file": "", "auto_publish": false,
      "results_repository": "", "results_branch": "archive", "scan_seconds": 1, "max_parallelism": 10, "max_model_parallelism": 7,
      "resource_limits": {"inference-ollama": 3}, "extension": {"choice": "preserve"}}
    saveConfig(root, config)
    let reloaded = loadConfig(root)
    check reloaded == config
    check reloaded["roots"].len == 0
    check reloaded["secrets_file"].getStr == ""
    check not reloaded["auto_publish"].getBool
    let partial = %*{"secrets_file": "", "extension": 7}
    saveConfig(root, partial)
    check not partial.hasKey("roots")
    let saved = readJson(root / "config.json")
    check saved.hasKey("roots")
    check saved["secrets_file"].getStr == ""
    check saved["extension"].getInt == 7

  test "malformed or wrongly typed files are diagnosed without values or rewrites":
    let root = createTempDir("omnitest-config-invalid-", "")
    defer: removeDir(root)
    for candidate in invalidConfigurations():
      let original = pretty(candidate.value) & "\n"
      writeFile(root / "config.json", original)
      let message = failure(proc() = discard loadConfig(root))
      check candidate.field in message
      check "fixture-private-value" notin message
      check readFile(root / "config.json") == original
    for original in ["", "{\"token\":\"fixture-private-value\", broken"]:
      writeFile(root / "config.json", original)
      let message = failure(proc() = discard loadConfig(root))
      check "Invalid JSON" in message
      check "fixture-private-value" notin message
      check readFile(root / "config.json") == original

  test "an invalid save preserves configuration and unrelated state":
    let root = createTempDir("omnitest-config-save-", "")
    defer: removeDir(root)
    saveConfig(root, %*{"roots": [], "secrets_file": "", "extension": "keep"})
    let original = readFile(root / "config.json")
    writeFile(root / "state.sqlite3", "state-file-fixture")
    writeFile(root / "profiles/existing.json", "profile-file-fixture")
    for candidate in invalidConfigurations():
      let message = failure(proc() = saveConfig(root, candidate.value))
      check candidate.field in message
      check "fixture-private-value" notin message
      check readFile(root / "config.json") == original
    let absent = root / "must-not-be-created"
    check "JSON object" in failure(proc() = saveConfig(absent, nil))
    check not dirExists(absent)
    check readFile(root / "state.sqlite3") == "state-file-fixture"
    check readFile(root / "profiles/existing.json") == "profile-file-fixture"

  test "directory and special-file configuration paths are not treated as missing":
    let root = createTempDir("omnitest-config-paths-", "")
    defer: removeDir(root)
    createDir(root / "config.json")
    check "regular JSON file" in failure(proc() = discard loadConfig(root))
    check "regular JSON file" in failure(proc() = saveConfig(root, newJObject()))
    check dirExists(root / "config.json")
    removeDir(root / "config.json")
    check posix.mkfifo((root / "config.json").cstring, Mode(0o600)) == 0
    check "regular JSON file" in failure(proc() = discard loadConfig(root))
    check "regular JSON file" in failure(proc() = saveConfig(root, newJObject()))
    removeFile(root / "config.json")
    createSymlink(root / "absent-target", root / "config.json")
    check "Cannot read config.json" in failure(proc() = discard loadConfig(root))
    check "Cannot save config.json" in failure(proc() = saveConfig(root, newJObject()))
    check symlinkExists(root / "config.json")

  test "file paths in place of state directories are preserved with a readable error":
    let base = createTempDir("omnitest-state-paths-", "")
    defer: removeDir(base)
    let fileRoot = base / "state-file"
    writeFile(fileRoot, "root-file-fixture")
    check "state directory" in failure(proc() = discard loadConfig(fileRoot))
    check readFile(fileRoot) == "root-file-fixture"
    let root = base / "state"
    createDir(root)
    writeFile(root / "profiles", "profiles-file-fixture")
    check "state directory" in failure(proc() = discard loadConfig(root))
    check readFile(root / "profiles") == "profiles-file-fixture"

suite "lock error classification":
  test "only real contention is reported as LockBusyError":
    let root = createTempDir("omnitest-lock-kind-", "")
    defer: removeDir(root)
    let path = root / "active.lock"
    let first = acquireLock(path)
    try:
      expect LockBusyError: discard acquireLock(path)
    finally:
      releaseLock(first)
    let available = acquireLock(path)
    releaseLock(available)
    let directory = root / "cannot-be-a-lock-file"
    createDir(directory)
    var mistakenForContention = false
    var message = ""
    try:
      discard acquireLock(directory)
    except LockBusyError:
      mistakenForContention = true
    except OmniError as error:
      message = error.msg
    check not mistakenForContention
    check message.startsWith("Cannot acquire lock")
    check dirExists(directory)
