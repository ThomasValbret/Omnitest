## Deterministic, sanitized reports and publication to one central results branch.
## Git plumbing writes objects and a temporary index, never the source HEAD/index.
import std/[os, json, strutils, strtabs]
import posix
import ./common, ./storage, ./environment, ./projects
import ./native_projection, ./github, ./proof_depth
import ./performance

const ReportFiles = ["report.json", "report.md", "junit.xml"]

proc nodeField(node: JsonNode, key: string): JsonNode =
  if node != nil and node.kind == JObject and node.hasKey(key): node[key]
  else: newJNull()

proc reportDirectory(root: string, run: JsonNode): string =
  let id = common.getStr(run, "id")
  if not environment.validName(id):
    raise newException(OmniError, "Invalid campaign identifier")
  safePath(root / "runs", id / "reports")

proc durableText(path, content: string) =
  createDir(parentDir(path))
  let temporary = path & "." & newId("tmp")
  let fd = posix.open(temporary.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, Mode(0o600))
  if fd < 0: raise newException(OmniError, "Cannot create report")
  var open = true
  try:
    var offset = 0
    while offset < content.len:
      let n = posix.write(fd, unsafeAddr content[offset], content.len - offset)
      if n < 0:
        if errno == EINTR: continue
        raise newException(OmniError, "Cannot write report")
      if n == 0: raise newException(OmniError, "Incomplete report write")
      offset += n
    if fsync(fd) != 0: raise newException(OmniError, "Cannot sync report")
    discard posix.close(fd)
    open = false
    moveFile(temporary, path)
    let dirFd = posix.open(parentDir(path).cstring, O_RDONLY or O_CLOEXEC)
    if dirFd >= 0:
      discard fsync(dirFd)
      discard posix.close(dirFd)
  finally:
    if open: discard posix.close(fd)
    if fileExists(temporary): removeFile(temporary)

proc reportSecrets(root: string, run: JsonNode): seq[string] =
  if run.hasKey("native"):
    # Native reports contain the typed public projection only. Its adapter is
    # responsible for exporting/scanning its native bundle; don't parse .yek.
    return @[]
  let store = openStore(root)
  defer: store.close()
  var project = if run.hasKey("card"): run["project_record"]
    else: getProject(store, common.getStr(run, "project"))
  let manifest = nodeField(run, "manifest")
  if project.kind == JNull:
    project = %*{"name": common.getStr(run, "project"), "path": common.getStr(run, "path"),
      "profile": common.getStr(nodeField(manifest, "environment"), "profile", common.getStr(run, "project"))}
  if manifest.kind == JObject:
    result = secretValues(root, project, manifest)

proc copyScalar(source, target: JsonNode, name: string) =
  if source != nil and source.kind == JObject and source.hasKey(name) and
      source[name].kind in {JString, JInt, JFloat, JBool}:
    target[name] = source[name]

proc maskStrings(node: JsonNode, secrets: seq[string]): JsonNode =
  case node.kind
  of JString: result = %redact(node.getStr, secrets)
  of JArray:
    result = newJArray()
    for item in node: result.add maskStrings(item, secrets)
  of JObject:
    result = newJObject()
    for key, value in node: result[key] = maskStrings(value, secrets)
  else: result = node

proc failureKind(unit: JsonNode, approvedPlan = false): string =
  let status = common.getStr(unit, "status")
  if common.getStr(unit, "reason") == "stop_on_error": return "stopped_after_error"
  case status
  of "failed":
    if approvedPlan and unit["attempts"].len > 0 and
        getInt(unit["attempts"][unit["attempts"].len - 1], "exit_code") == 2:
      return "plan_runner_refused"
    if common.getStr(unit, "kind") == "prepare": "preparation_failed" else: "test_failed"
  of "timeout": "timeout"
  of "crashed": "signal"
  of "interrupted": "interrupted"
  of "blocked":
    if unit["attempts"].len > 0:
      let last = unit["attempts"][unit["attempts"].len - 1]
      if "executable is unavailable" in common.getStr(last, "reason"): return "missing_executable"
    if "collection" in common.getStr(unit, "reason").toLowerAscii: return "collection_failed"
    "blocked"
  else: ""

proc approvedDiagnostics(run: JsonNode): bool =
  let version = getInt(run, "runner_diagnostics_version")
  version == 1 or (version == 2 and run.hasKey("card") and run["card"].hasKey("plan_sha256"))

proc copyRunnerDiagnostics(run, attempt, entry: JsonNode) =
  let version = getInt(run, "runner_diagnostics_version")
  let diagnostic = common.getStr(attempt, "runner_reported_diagnostic")
  if version == 1:
    if common.getStr(attempt, "status") == "failed" and
        getInt(attempt, "exit_code") == 2 and diagnostic in RunnerDiagnosticCodes:
      entry["runner_reported_diagnostic"] = %diagnostic
  elif version == 2 and common.getStr(attempt, "status") in
      ["failed", "blocked", "crashed", "timeout", "interrupted"]:
    let details = runnerDiagnosticProjection(nodeField(attempt, "runner_diagnostics"))
    if details.hasKey("code") and details["code"].getStr == diagnostic:
      entry["runner_reported_diagnostic"] = %diagnostic
      entry["runner_diagnostics"] = details

proc errorCard*(run: JsonNode): JsonNode =
  ## Only controlled classifications and exit metadata may leave the machine.
  if not run.hasKey("card") or not getBool(run, "execution_complete") or
      common.getStr(run, "status") == "passed": return newJNull()
  var failures = newJArray()
  for unit in run["units"]:
    if common.getStr(unit, "status") == "passed":
      if common.getStr(unit, "kind") == "test": return newJNull()
      continue
    let kind = failureKind(unit, approvedDiagnostics(run))
    if kind.len == 0 or kind == "stopped_after_error": continue
    let entry = %*{"phase": unit["kind"], "unit": unit["id"], "cause": kind}
    if unit.hasKey("selector"): entry["test"] = %common.getStr(unit, "selector").split('[')[0]
    if unit["attempts"].len > 0:
      let last = unit["attempts"][unit["attempts"].len - 1]
      for field in ["exit_code", "signal", "duration_ms"]: copyScalar(last, entry, field)
      if getInt(run, "runner_diagnostics_version") == 2 or kind == "plan_runner_refused":
        copyRunnerDiagnostics(run, last, entry)
    failures.add entry
  result = %*{"schema_version": 1, "project": run["project"], "number": run["card"]["number"],
     "run_id": run["id"], "source_sha": run["source_sha"], "status": run["status"],
     "failures": failures}
  result["performance"] = performanceSummary(run)
  if getBool(run, "abandoned"): result["abandoned"] = %true
  if runProofDepth(run) > 1:
    result["proof_depth"] = %runProofDepth(run)
    result["proof_manifest"] = %"evidence/manifest.json"

proc reportFiles(run: JsonNode, directory: string): seq[string] =
  result = @ReportFiles
  if errorCard(run).kind == JObject: result.add "errorcard.json"
  if getBool(run, "execution_complete"):
    result.add evidenceFiles(directory, runProofDepth(run))

proc reportMetadata(run: JsonNode): JsonNode =
  ## An allowlist, not the persisted campaign with a few fields removed. Neither
  ## publication bookkeeping nor updated_at changes the immutable published run.
  result = %*{"schema_version": 1}
  result["performance"] = performanceSummary(run)
  for field in ["id", "project", "source_sha", "status", "created_at", "omnitest_version",
                "manifest_digest", "profile", "profile_version", "parallelism", "model_parallelism"]:
    copyScalar(run, result, field)
  if run.hasKey("card"):
    result["card_number"] = run["card"]["number"]
    if run["card"].hasKey("test_branch"): result["test_branch"] = run["card"]["test_branch"]
    if run["card"].hasKey("plan_sha256"): result["plan_sha256"] = run["card"]["plan_sha256"]
    result["session"] = run["card"]["session"]
    result["stop_on_error"] = %getBool(run["card"], "stop_on_error")
    if errorCard(run).kind == JObject: result["error_card"] = %"errorcard.json"
  if getBool(run, "abandoned"): result["abandoned"] = %true
  if runProofDepth(run) > 1:
    result["proof_depth"] = %runProofDepth(run)
    if getBool(run, "execution_complete"): result["proof_manifest"] = %"evidence/manifest.json"
  let repository = common.getStr(run, "source_repository")
  if repository.len > 0:
    validateRepositoryUrl(repository)
    result["source_repository"] = %repository
  let host = nodeField(run, "host")
  if host.kind == JObject:
    result["host"] = newJObject()
    for field in ["os", "architecture"]: copyScalar(host, result["host"], field)
  let toolchains = nodeField(run, "toolchains")
  if toolchains.kind == JObject:
    result["toolchains"] = %*{"checks": []}
    copyScalar(toolchains, result["toolchains"], "ok")
    let checks = nodeField(toolchains, "checks")
    if checks.kind == JArray:
      for check in checks:
        var entry = newJObject()
        for field in ["tool", "name", "expected", "actual", "ok", "status"]:
          copyScalar(check, entry, field)
        result["toolchains"]["checks"].add entry
  result["units"] = newJArray()
  let units = nodeField(run, "units")
  if units.kind == JArray:
    for unit in units:
      var item = newJObject()
      for field in ["id", "kind", "status", "optional", "suite_id", "had_failure",
                    "cache_hit", "cached_from_run", "cached_at"]:
        copyScalar(unit, item, field)
      if run.hasKey("card"):
        if unit.hasKey("selector"): item["test"] = %common.getStr(unit, "selector").split('[')[0]
      if run.hasKey("card") or getInt(run, "runner_diagnostics_version") == 2:
        let cause = failureKind(unit, approvedDiagnostics(run))
        if cause.len > 0: item["cause"] = %cause
      item["attempts"] = newJArray()
      let attempts = nodeField(unit, "attempts")
      if attempts.kind == JArray:
        for attempt in attempts:
          var entry = newJObject()
          for field in ["number", "index", "status", "exit_code", "code", "signal",
                        "duration_ms", "started_at", "finished_at", "parallelism", "model_parallelism", "capacity_wait_ms"]:
            copyScalar(attempt, entry, field)
          for field in PerformanceFields:
            if attempt.hasKey(field) and attempt[field].kind == JInt and attempt[field].getBiggestInt >= 0:
              entry[field] = attempt[field]
          if runProofDepth(run) > 1: copyScalar(attempt, entry, "id")
          copyRunnerDiagnostics(run, attempt, entry)
          item["attempts"].add entry
      result["units"].add item
  if run.hasKey("native"):
    result["schema_version"] = %2
    result["driver"] = %"native_campaign"
    result["outcome_policy"] = %"qualified_execution"
    result["native"] = nativeProjection(run, includePublication = false)
    result["discovery_source_sha"] = result["source_sha"]
    let operatorSource = common.getStr(result["native"], "source_sha")
    if operatorSource.len > 0: result["source_sha"] = %operatorSource
    result["publication_receipts_path"] = %("native-publications/" & common.getStr(run, "id") & "/")
proc md(text: string): string =
  text.replace("|", "\\|").replace("\r", " ").replace("\n", " ").replace("`", "'")

proc xml(text: string): string =
  result = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    .replace("\"", "&quot;").replace("'", "&apos;")
  # XML 1.0 does not permit arbitrary control characters.
  var clean = ""
  for c in result:
    if ord(c) >= 32 or c in {'\n', '\r', '\t'}: clean.add c
  result = clean

proc makeMarkdown(report: JsonNode): string =
  result = "# Omnitest campaign " & md(common.getStr(report, "id")) & "\n\n" &
    "- Project: **" & md(common.getStr(report, "project")) & "**\n" &
    "- Tested source commit: `" & md(common.getStr(report, "source_sha")) & "`\n" &
    "- Campaign status: **" & md(common.getStr(report, "status")) & "**\n" &
    "- Created: " & md(common.getStr(report, "created_at")) & "\n"
  if getBool(report, "abandoned"): result.add "- Abandoned by operator; no replay.\n"
  if report.hasKey("card_number"):
    result.add "- Card #" & $getInt(report, "card_number") & " (" & md(common.getStr(report, "session")) & ")\n"
  if report.hasKey("test_branch"):
    result.add "- Tested branch: `" & md(common.getStr(report, "test_branch")) & "`\n"
  if report.hasKey("error_card"):
    result.add "- No successful test. See [errorcard.json](errorcard.json) for failure details.\n"
  if report.hasKey("proof_depth"):
    result.add "- Proof depth: " & $getInt(report, "proof_depth") & "\n"
    if report.hasKey("proof_manifest"):
      result.add "- See [evidence/manifest.json](evidence/manifest.json) for the public evidence inventory and collection status.\n"
  if report.hasKey("parallelism"):
    result.add "- Execution width: " & $getInt(report, "parallelism") & "\n"
  if report.hasKey("model_parallelism"):
    result.add "- Model worker width: " & $getInt(report,"model_parallelism") & "\n"
  if report.hasKey("performance"):
    result.add "- Performance: numeric attempt wall time, queue time and available CPU/resource measurements in report.json; missing samples are null.\n"
  for field in ["source_repository", "omnitest_version", "manifest_digest", "profile", "profile_version"]:
    if report.hasKey(field): result.add "- " & field & ": `" & md(common.getStr(report, field)) & "`\n"
  let host = nodeField(report, "host")
  if host.kind == JObject:
    result.add "- Host: " & md(common.getStr(host, "os")) & " / " & md(common.getStr(host, "architecture")) & "\n"
  result.add "\nThe source commit above identifies what was tested. Publication does not validate a newer revision.\n\n"
  if report.hasKey("native"):
    let native = report["native"]
    let execution = native["result"]["execution"]
    let harness = native["result"]["harness"]
    let counts = native["result"]["results"]["counts"]
    result.add "## Native campaign\n\n" &
      "- Adapter: `" & md(common.getStr(native, "adapter")) & "`\n" &
      "- Campaign: `" & md(common.getStr(native, "native_campaign_id")) & "`\n" &
      "- Plan SHA-256: `" & md(common.getStr(native, "plan_sha256")) & "`\n" &
      "- Execution: **" & md(common.getStr(execution, "state", "unknown")) & "**\n" &
      "- Harness qualified: **" & $getBool(harness, "qualified") & "**\n\n" &
      "The exit policy is qualified execution. Model results remain separate:\n\n" &
      "| Passed | Failed | Blocked | Indeterminate | Not started |\n|---:|---:|---:|---:|---:|\n| " &
      $getInt(counts, "passed") & " | " & $getInt(counts, "failed") & " | " &
      $getInt(counts, "blocked") & " | " & $getInt(counts, "indeterminate") & " | " &
      $getInt(counts, "not_started") & " |\n\n" &
      "Verified destination receipts are published separately under `" &
      md(common.getStr(report, "publication_receipts_path")) & "`. This execution report stays immutable.\n\n"
  let toolchains = nodeField(report, "toolchains")
  if toolchains.kind == JObject and toolchains["checks"].len > 0:
    result.add "## Toolchain versions\n\n| Tool | Required | Observed | Status |\n|---|---|---|---|\n"
    for check in toolchains["checks"]:
      result.add "| " & md(common.getStr(check, "tool", common.getStr(check, "name"))) & " | " &
        md(common.getStr(check, "expected")) & " | " & md(common.getStr(check, "actual")) & " | " &
        md(common.getStr(check, "status")) & " |\n"
    result.add "\n"
  result.add "## Units\n\n| Unit | Kind | Status | Attempts | Preparation cache |\n|---|---|---|---:|---|\n"
  for unit in report["units"]:
    result.add "| " & md(common.getStr(unit, "id")) & " | " & md(common.getStr(unit, "kind")) &
      " | " & md(common.getStr(unit, "status")) & " | " & $unit["attempts"].len & " | " &
      (if getBool(unit, "cache_hit"): md(common.getStr(unit, "cached_from_run")) else: "—") & " |\n"
  var diagnosticHeading = false
  for unit in report["units"]:
    for attempt in unit["attempts"]:
      if attempt.hasKey("runner_diagnostics"):
        if not diagnosticHeading:
          result.add "\n## Runner-reported diagnostics\n\n"
          diagnosticHeading = true
        result.add "- " & md(common.getStr(unit, "id")) & ": `" &
          md($attempt["runner_diagnostics"]) & "`\n"
  result.add "\nReports intentionally contain selected result metadata; credentials and raw process logs are not published.\n"

proc makeJunit(report: JsonNode): string =
  var cases = ""
  var failures, errors, skipped, tests: int
  if report.hasKey("native"):
    let native = report["native"]
    let counts = native["result"]["results"]["counts"]
    inc tests
    cases.add "    <testcase name=\"native-campaign-qualification\" classname=\"" &
      xml(common.getStr(report, "project")) & "\">\n"
    if not getBool(native["result"]["harness"], "qualified"):
      inc errors
      cases.add "      <error message=\"Native harness did not qualify the execution\"/>\n"
    cases.add "      <system-out>Business results: passed=" & $getInt(counts, "passed") &
      "; failed=" & $getInt(counts, "failed") & "; blocked=" & $getInt(counts, "blocked") &
      "; indeterminate=" & $getInt(counts, "indeterminate") & "</system-out>\n    </testcase>\n"
  for unit in report["units"]:
    inc tests
    cases.add "    <testcase name=\"" & xml(common.getStr(unit, "id")) & "\" classname=\"" &
      xml(common.getStr(report, "project") & "." & common.getStr(unit, "kind")) & "\">\n"
    let status = common.getStr(unit, "status")
    case status
    of "passed": discard
    of "blocked":
      if common.getStr(unit, "cause") == "stopped_after_error":
        inc skipped
        cases.add "      <skipped message=\"stop_on_error\"/>\n"
      else:
        inc errors
        cases.add "      <error message=\"blocked\"/>\n"
    of "failed":
      inc failures
      cases.add "      <failure message=\"Unit failed\"/>\n"
    of "skipped":
      if getBool(unit, "optional"):
        inc skipped
        cases.add "      <skipped message=\"Optional unit skipped\"/>\n"
      else:
        inc errors
        cases.add "      <error message=\"Required unit was skipped\"/>\n"
    else:
      inc errors
      cases.add "      <error message=\"" & xml(status) & "\"/>\n"
    var diagnostics: seq[string]
    for attempt in unit["attempts"]:
      if attempt.hasKey("runner_diagnostics"):
        diagnostics.add($attempt["runner_diagnostics"])
    if diagnostics.len > 0:
      cases.add "      <system-out>" & xml(diagnostics.join("\n")) & "</system-out>\n"
    cases.add "    </testcase>\n"
  if common.getStr(report, "status") != "passed" and failures == 0 and errors == 0:
    inc tests
    inc errors
    cases.add "    <testcase name=\"campaign-completion\"><error message=\"Campaign did not pass\"/></testcase>\n"
  result = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n  <testsuite name=\"" &
    xml(common.getStr(report, "project")) & "\" tests=\"" & $tests & "\" failures=\"" & $failures &
    "\" errors=\"" & $errors & "\" skipped=\"" & $skipped & "\">\n" &
    "    <properties><property name=\"source_sha\" value=\"" & xml(common.getStr(report, "source_sha")) &
    "\"/><property name=\"run_id\" value=\"" & xml(common.getStr(report, "id")) & "\"/></properties>\n" &
    cases & "  </testsuite>\n</testsuites>\n"

proc writeReports*(root: string, run: JsonNode): string =
  ensureState(root)
  result = reportDirectory(root, run)
  createDir(result)
  let metadata = reportMetadata(run)
  let inputFingerprint = digest($metadata)
  let sealPath = result / "sealed.json"
  if fileExists(sealPath):
    let seal = readJson(sealPath)
    if common.getStr(seal, "input_fingerprint") != inputFingerprint:
      raise newException(OmniError, "Sealed campaign results changed; use a new campaign identifier")
    if runProofDepth(run) > 1 and getBool(run, "execution_complete"):
      let path = safePath(result, "evidence/manifest.json")
      if not fileExists(path) or common.getStr(seal["files"], "evidence/manifest.json") != digest(readFile(path)):
        raise newException(OmniError, "Sealed campaign proof manifest is missing or corrupted")
    let files = reportFiles(run, result)
    if seal["files"].len != files.len:
      raise newException(OmniError, "Sealed campaign report inventory changed")
    for filename in files:
      if not fileExists(result / filename) or
          common.getStr(seal["files"], filename) != digest(readFile(result / filename)):
        raise newException(OmniError, "Sealed campaign report is missing or corrupted")
    return
  # Apply known-value masking even to narrow metadata. Persist the final report
  # once so later credential rotation cannot change an immutable published run.
  let secrets = reportSecrets(root, run)
  if getBool(run, "execution_complete") and runProofDepth(run) > 1:
    snapshotProof(parentDir(result), result, run, secrets)
  let report = maskStrings(metadata, secrets)
  let failure = errorCard(run)
  if failure.kind == JObject:
    writeJson(result / "errorcard.json", maskStrings(failure, secrets))
  writeJson(result / "report.json", report)
  durableText(result / "report.md", makeMarkdown(report))
  durableText(result / "junit.xml", makeJunit(report))
  if getBool(run, "execution_complete"):
    var seal = %*{"input_fingerprint": inputFingerprint, "files": {}}
    for filename in reportFiles(run, result):
      seal["files"][filename] = %digest(readFile(result / filename))
    writeJson(sealPath, seal)

proc publication(status, reason: string, retryable = true): JsonNode =
  %*{"status": status, "reason": reason, "retryable": retryable}

proc git(args: seq[string], cwd: string, env: StringTableRef): tuple[output: string, code: int] =
  runCmd(@["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0",
    "-c", "push.gpgSign=false"] & args, cwd, env, 180)

proc gitMust(args: seq[string], cwd: string, env: StringTableRef): string =
  let response = git(args, cwd, env)
  if response.code != 0: raise newException(OmniError, "Publication Git operation failed")
  response.output.strip

proc branchValid(branch: string, cwd: string, env: StringTableRef): bool =
  branch.len > 0 and git(@["check-ref-format", "refs/heads/" & branch], cwd, env).code == 0

proc existingMatches(base, prefix, directory, cwd: string, env: StringTableRef,
                     files: seq[string]): int =
  ## 0 absent, 1 exact match, -1 existing but different/incomplete.
  let exists = git(@["cat-file", "-e", base & ":" & prefix], cwd, env)
  if exists.code != 0: return 0
  for filename in files:
    let objectId = git(@["rev-parse", "--verify", base & ":" & prefix & "/" & filename], cwd, env)
    let localId = git(@["hash-object", "--no-filters", directory / filename], cwd, env)
    if objectId.code != 0 or localId.code != 0 or objectId.output.strip != localId.output.strip:
      return -1
  let entries = gitMust(@["ls-tree", "-r", "--name-only", base & ":" & prefix], cwd, env).splitLines
  if entries.len != files.len: return -1
  1

proc publishDirectory(root: string, run: JsonNode, directory, prefix: string,
                      files: seq[string]): JsonNode =
  ensureState(root)
  let config = loadConfig(root)
  let destination = if run.hasKey("card"): run["card"] else: config
  let repository = common.getStr(destination, "results_repository")
  let branch = common.getStr(destination, "results_branch", "results")
  if repository.len == 0:
    return publication("pending", "Results repository is not configured")
  try:
    validateRepositoryUrl(repository)
  except OmniError:
    return publication("blocked", "Invalid results repository", false)
  let native = nodeField(run, "native")
  let historical = common.getStr(nodeField(native, "execution"), "repository")
  var cwd = if historical.len > 0 and dirExists(historical): historical
    else: common.getStr(run, "path")
  if not run.hasKey("card") and not dirExists(cwd): return publication("pending", "Project checkout is unavailable")
  var lock = -1.cint
  for attempt in 0..600:
    try:
      lock = acquireLock(root / "locks" / "publish.lock")
      break
    except LockBusyError:
      if not run.hasKey("card") or attempt == 600: raise
      sleep(50)
  defer: releaseLock(lock)
  if run.hasKey("card"):
    # A local project may not have .git. Keep all technical refs in state.
    cwd = root / "publish" / "cards.git"
    if not dirExists(cwd):
      discard checkedCmd(@["git", "init", "--bare", cwd], root, gitEnvironment())
  let index = root / "publish" / newId("index")
  var env = gitEnvironment()
  env["GIT_INDEX_FILE"] = index
  env["GIT_AUTHOR_NAME"] = "Omnitest"
  env["GIT_AUTHOR_EMAIL"] = "omnitest@localhost"
  env["GIT_COMMITTER_NAME"] = "Omnitest"
  env["GIT_COMMITTER_EMAIL"] = "omnitest@localhost"
  defer:
    if fileExists(index): removeFile(index)
    if fileExists(index & ".lock"): removeFile(index & ".lock")
  if not branchValid(branch, cwd, env): return publication("blocked", "Invalid results branch", false)
  let remoteRef = "refs/heads/" & branch
  let privateRef = "refs/omnitest/results"
  try:
    for attempt in 0 ..< 3:
      # The '+' updates only our private technical ref. It is not a branch and
      # never forces a remote update; the subsequent push is always ordinary.
      let fetched = git(@["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", repository,
        "+" & remoteRef & ":" & privateRef], cwd, env)
      var base = ""
      if fetched.code != 0:
        if githubHttps(repository) and authFailure(fetched.output):
          result = publication("pending", githubError(repository))
          result["auth_required"] = %true
          return
        if not run.hasKey("card") or
            git(@["ls-remote", "--exit-code", "--heads", repository, remoteRef], cwd, env).code != 2:
          return publication("pending", "Cannot fetch results. Check repository access and branch, then use omnitest publish.")
      else:
        base = gitMust(@["rev-parse", "--verify", privateRef & "^{commit}"], cwd, env)
      case (if base.len == 0: 0 else: existingMatches(base, prefix, directory, cwd, env, files))
      of 1:
        result = publication("published", "Identical campaign results already exist", false)
        result["commit"] = %base
        result["branch"] = %branch
        result["path"] = %prefix
        return
      of -1:
        return publication("blocked", "Run identifier already exists with different results", false)
      else: discard
      discard gitMust(@["read-tree", if base.len == 0: "--empty" else: base], cwd, env)
      for filename in files:
        let blob = gitMust(@["hash-object", "-w", "--no-filters", directory / filename], cwd, env)
        discard gitMust(@["update-index", "--add", "--cacheinfo",
          "100644," & blob & "," & prefix & "/" & filename], cwd, env)
      let tree = gitMust(@["write-tree"], cwd, env)
      var args = @["-c", "commit.gpgsign=false", "commit-tree", tree]
      if base.len > 0: args.add(@["-p", base])
      let commit = gitMust(args & @["-m", "Omnitest results " & common.getStr(run, "id")], cwd, env)
      let pushed = git(@["push", "--porcelain", repository, commit & ":" & remoteRef], cwd, env)
      if pushed.code != 0 and githubHttps(repository) and authFailure(pushed.output):
        result = publication("pending", githubError(repository))
        result["auth_required"] = %true
        return
      if pushed.code == 0:
        let verified = git(@["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", repository,
          "+" & remoteRef & ":" & privateRef], cwd, env)
        if verified.code == 0:
          let remoteCommit = gitMust(@["rev-parse", "--verify", privateRef & "^{commit}"], cwd, env)
          if existingMatches(remoteCommit, prefix, directory, cwd, env, files) == 1:
            result = publication("published", "Results published and remote blobs verified", false)
            result["commit"] = %remoteCommit
            result["branch"] = %branch
            result["path"] = %prefix
            return
      # A competing writer, a lost success response, and an unavailable network
      # are all reconciled by refetching and checking the immutable run path.
    publication("pending", "Push did not complete after bounded retries; results remain local")
  except CatchableError:
    publication("pending", "Publication could not complete; results remain local")

proc publishRun*(root: string, run: JsonNode): JsonNode =
  let manifest = nodeField(run, "manifest")
  if not getBool(nodeField(manifest, "publication"), "enabled", true):
    return publication("disabled", "Publication is disabled for this project", false)
  if not getBool(run, "execution_complete"):
    return publication("pending", "Campaign execution is not sealed", true)
  if common.getStr(run, "status") notin ["passed", "failed", "blocked", "interrupted"]:
    return publication("pending", "Campaign is not terminal", true)
  let directory = writeReports(root, run)
  publishDirectory(root, run, directory, "runs/" & common.getStr(run, "id"), reportFiles(run, directory))

proc publishNativeIndex*(root: string, run: JsonNode): JsonNode =
  ## Receipt updates have their own immutable identity; they never rewrite a
  ## sealed execution report or race a second publisher on the native branch.
  if not getBool(nodeField(nodeField(run, "manifest"), "publication"), "enabled", true):
    return publication("disabled", "Publication is disabled for this project", false)
  if not getBool(run, "execution_complete"):
    return publication("pending", "Native campaign remains resumable", false)
  let projected = nativeProjection(run)
  var snapshot = %*{"schema_version": 1, "run_id": common.getStr(run, "id"),
    "native_campaign_id": common.getStr(projected, "native_campaign_id"),
    "plan_sha256": common.getStr(projected, "plan_sha256"),
    "publication": nodeField(projected, "publication")}
  let identity = digest($snapshot)
  let directory = safePath(root / "runs", common.getStr(run, "id") & "/publication-receipts/" & identity)
  if not fileExists(directory / "receipt.json"):
    writeJson(directory / "receipt.json", snapshot)
  elif readJson(directory / "receipt.json") != snapshot:
    raise newException(OmniError, "Native publication receipt snapshot changed; evidence was preserved")
  publishDirectory(root, run, directory, "native-publications/" &
    common.getStr(run, "id") & "/" & identity, @["receipt.json"])
