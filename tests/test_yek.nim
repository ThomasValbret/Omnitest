import std/[unittest, json, os, tempfiles, strtabs, strutils]
import posix
import omnitest/[common, yek]

proc parseError(data: string): string =
  try:
    discard parseYek(data, "selected")
  except OmniError as error:
    return error.msg
  raise newException(AssertionDefect, "Expected the malformed fixture to be rejected")

proc fixtureConfig(root, source: string) =
  saveConfig(root, %*{"secrets_file": source})

suite "yek data parser":
  test "project normalization has exactly one alias":
    check canonicalProject(" NimAgentLIBRARY \t") == "nimagent"
    check canonicalProject(" NIMAGENT ") == "nimagent"
    check canonicalProject(" Nim-Agent ") == "nim-agent"
    check canonicalProject("NimAgent_Library") == "nimagent_library"
    check canonicalProject("nimagentlibrarywork") == "nimagentlibrarywork"
    check canonicalProject(" other-project ") == "other-project"

  test "BOM CRLF comments blanks and key case preserve literal values":
    let data = "\xEF\xBB\xBF; fixture comment\r\n\r\n[ NimAgentLibrary ]\r\n" &
      "  openai_api_key = \"fixture=a=#;$HOME`literal`\\n\" \r\n" &
      "Ollama_Api_Key='second=fixture#;$OTHER'\r\n" &
      " # comment after indentation\r\nINTEGER=12345\r\nEMPTY=\r\n" &
      "QUOTED_SPACE=' keep spaces '\r\n\r\n[unrelated]\r\n" &
      "OPENAI_API_KEY=unrelated-fixture\r\n"
    let selected = parseYek(data, "NIMAGENT")
    check selected.status == "matched"
    check selected.section == "nimagent"
    check selected.source == ""
    check selected.values.len == 5
    check selected.values["OPENAI_API_KEY"] == "fixture=a=#;$HOME`literal`\\n"
    check selected.values["OLLAMA_API_KEY"] == "second=fixture#;$OTHER"
    check selected.values["INTEGER"] == "12345"
    check selected.values["EMPTY"] == ""
    check selected.values["QUOTED_SPACE"] == " keep spaces "
    check not selected.values.hasKey("openai_api_key")

  test "first equals and inline punctuation are literal data":
    let selected = parseYek("[selected]\nTOKEN = first=second= #literal ;literal $(data)`data`\n", "selected")
    check selected.values["TOKEN"] == "first=second= #literal ;literal $(data)`data`"

  test "only the exact selected section contributes variables":
    let data = "[nimagentlibrary]\nTOKEN=alias-fixture\n[other]\nTOKEN=other-fixture\n"
    check parseYek(data, "nimagent").values["TOKEN"] == "alias-fixture"
    let absent = parseYek(data, "nimagentwork")
    check absent.status == "unmatched"
    check absent.section == "nimagentwork"
    check absent.values.len == 0
    check parseYek("[selected]\n# no values yet\n", "selected").status == "matched"
    check parseYek("\xEF\xBB\xBF", "selected").status == "unmatched"

  test "normalized section and variable duplicates are rejected without contents":
    let sectionError = parseError("[SensitiveFixture]\nTOKEN=fixture-value\n[ sensitivefixture ]\n")
    check sectionError == "Invalid .yek at line 3: duplicate section after project normalization"
    check "SensitiveFixture" notin sectionError
    check "fixture-value" notin sectionError
    check parseError("[nimagent]\nTOKEN=fixture\n[NIMAGENTLIBRARY]\n") ==
      "Invalid .yek at line 3: duplicate section after project normalization"
    check parseError("[selected]\nOPENAI_API_KEY=first-fixture\n openai_api_key = second-fixture\n") ==
      "Invalid .yek at line 3: duplicate variable after case normalization"
    # Validation also catches inconsistent sections that are not selected.
    check parseError("[unrelated]\nTOKEN=first-fixture\ntoken=second-fixture\n") ==
      "Invalid .yek at line 3: duplicate variable after case normalization"

  test "malformed lines produce only their number and a rule":
    for data in ["SENSITIVE_FIXTURE=value\n", "[SENSITIVE_FIXTURE\n",
                 "[selected]\nSENSITIVE_FIXTURE\n", "[selected]\nBAD-KEY=SENSITIVE_FIXTURE\n",
                 "[selected]\nTOKEN='SENSITIVE_FIXTURE\n",
                 "[selected]\nTOKEN=SENSITIVE_FIXTURE\0\n"]:
      let message = parseError(data)
      check message.startsWith("Invalid .yek at line ")
      check "SENSITIVE_FIXTURE" notin message
      check "BAD-KEY" notin message
    expect OmniError: discard parseYek("[ ]\n", "selected")
    expect OmniError: discard parseYek("[selected] # inline comment\n", "selected")

suite "yek source selection":
  test "local project name wins and the source is neither copied nor changed":
    let base = createTempDir("omnitest-yek-", "")
    defer: removeDir(base)
    let root = base / "state"
    let source = base / "fixture.yek"
    let contents = "[local]\nOPENAI_API_KEY=local-fixture\n[manifest-name]\nOPENAI_API_KEY=other-fixture\n"
    writeFile(source, contents)
    setFilePermissions(source, {fpUserRead, fpUserWrite, fpGroupRead})
    let permissions = getFilePermissions(source)
    fixtureConfig(root, source)
    let project = %*{"name": "LOCAL", "profile": "manifest-name",
      "manifest": {"name": "manifest-name", "environment": {"profile": "manifest-name"}}}
    let selected = projectSecrets(root, project)
    check selected.status == "matched"
    check selected.section == "local"
    check selected.source == source
    check selected.values["OPENAI_API_KEY"] == "local-fixture"
    check readFile(source) == contents
    check getFilePermissions(source) == permissions
    for file in walkDirRec(root): check file == root / "config.json"
    writeFile(source, "[local]\nOPENAI_API_KEY=updated-fixture\n")
    check projectSecrets(root, project).values["OPENAI_API_KEY"] == "updated-fixture"

  test "disabled missing and unmatched sources return initialized empty values":
    let root = createTempDir("omnitest-yek-status-", "")
    defer: removeDir(root)
    let project = %*{"name": "NimAgentLibrary"}
    fixtureConfig(root, "")
    let disabled = projectSecrets(root, project)
    check disabled.status == "disabled"
    check disabled.source == ""
    check disabled.section == "nimagent"
    check disabled.values.len == 0
    fixtureConfig(root, root / "absent-fixture.yek")
    let missing = projectSecrets(root, project)
    check missing.status == "missing"
    check missing.values.len == 0
    let source = root / "unmatched-fixture.yek"
    writeFile(source, "[another]\nTOKEN=unrelated-fixture\n")
    fixtureConfig(root, source)
    let unmatched = projectSecrets(root, project)
    check unmatched.status == "unmatched"
    check unmatched.section == "nimagent"
    check unmatched.values.len == 0

  test "relative source paths are resolved against the state root":
    let root = createTempDir("omnitest-yek-relative-", "")
    defer: removeDir(root)
    createDir(root / "fixtures")
    writeFile(root / "fixtures/local.yek", "[selected]\nTOKEN=relative-fixture\n")
    fixtureConfig(root, "fixtures/local.yek")
    let selected = projectSecrets(root, %*{"name": "selected"})
    check selected.source == "fixtures/local.yek"
    check selected.values["TOKEN"] == "relative-fixture"

  test "invalid configuration and nonregular sources fail without reading or blocking":
    let root = createTempDir("omnitest-yek-invalid-", "")
    defer: removeDir(root)
    let project = %*{"name": "selected"}
    writeJson(root / "config.json", %*{"secrets_file": 123})
    expect OmniError: discard projectSecrets(root, project)
    fixtureConfig(root, root)
    expect OmniError: discard projectSecrets(root, project)
    let fifo = root / "fifo-fixture.yek"
    check mkfifo(fifo.cstring, Mode(0o600)) == 0
    fixtureConfig(root, fifo)
    expect OmniError: discard projectSecrets(root, project)
    writeJson(root / "config.json", %*{"secrets_file": "invalid\0fixture"})
    expect OmniError: discard projectSecrets(root, project)
