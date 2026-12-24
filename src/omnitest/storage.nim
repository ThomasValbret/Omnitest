## Minimal prepared-statement binding keeps Omnitest independent of Nimble downloads.
import std/[json, os, strutils]
import ./common

type
  Sqlite = object
  Statement = object
  Store* = ref object
    handle: ptr Sqlite

const SqliteLib = "libsqlite3.so(|.0)"
proc sqliteOpen(path: cstring, db: var ptr Sqlite): cint {.importc: "sqlite3_open", dynlib: SqliteLib.}
proc sqliteClose(db: ptr Sqlite): cint {.importc: "sqlite3_close", dynlib: SqliteLib.}
proc sqliteExec(db: ptr Sqlite, sql: cstring, callback: pointer, data: pointer,
                error: ptr cstring): cint {.importc: "sqlite3_exec", dynlib: SqliteLib.}
proc sqlitePrepare(db: ptr Sqlite, sql: cstring, size: cint, stmt: var ptr Statement,
                   tail: ptr cstring): cint {.importc: "sqlite3_prepare_v2", dynlib: SqliteLib.}
proc sqliteBind(stmt: ptr Statement, index: cint, value: cstring, size: cint,
                destructor: pointer): cint {.importc: "sqlite3_bind_text", dynlib: SqliteLib.}
proc sqliteStep(stmt: ptr Statement): cint {.importc: "sqlite3_step", dynlib: SqliteLib.}
proc sqliteFinalize(stmt: ptr Statement): cint {.importc: "sqlite3_finalize", dynlib: SqliteLib.}
proc sqliteColumn(stmt: ptr Statement, index: cint): cstring {.importc: "sqlite3_column_text", dynlib: SqliteLib.}
proc sqliteTimeout(db: ptr Sqlite, ms: cint): cint {.importc: "sqlite3_busy_timeout", dynlib: SqliteLib.}

proc rawExec(store: Store, sql: string) =
  if sqliteExec(store.handle, sql.cstring, nil, nil, nil) != 0:
    raise newException(OmniError, "Cannot update campaign database")

proc openStore*(root: string): Store =
  ensureState(root)
  new(result)
  if sqliteOpen((root / "state.sqlite3").cstring, result.handle) != 0:
    if result.handle != nil: discard sqliteClose(result.handle)
    raise newException(OmniError, "Cannot open campaign database")
  discard sqliteTimeout(result.handle, 10000)
  try:
    var versionStatement: ptr Statement
    if sqlitePrepare(result.handle, "PRAGMA user_version", -1, versionStatement, nil) != 0:
      raise newException(OmniError, "Cannot inspect campaign database format")
    var version = -1
    try:
      if sqliteStep(versionStatement) == 100:
        let value = sqliteColumn(versionStatement, 0)
        if value != nil: version = parseInt($value)
    finally: discard sqliteFinalize(versionStatement)
    if version < 0 or version > 2:
      raise newException(OmniError, "Campaign database format is incompatible; state was preserved")
    rawExec(result, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")
    rawExec(result, """
      CREATE TABLE IF NOT EXISTS projects(name TEXT PRIMARY KEY, document TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS test_directories(path TEXT PRIMARY KEY, identity TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS runs(id TEXT PRIMARY KEY, project TEXT NOT NULL,
        created_at TEXT NOT NULL, updated_at TEXT NOT NULL, status TEXT NOT NULL,
        document TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS runs_project ON runs(project, created_at DESC);
      CREATE TABLE IF NOT EXISTS events(seq INTEGER PRIMARY KEY AUTOINCREMENT,
        run_id TEXT NOT NULL, created_at TEXT NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS native_requests(project TEXT NOT NULL,
        request_id TEXT NOT NULL, run_id TEXT NOT NULL UNIQUE,
        PRIMARY KEY(project,request_id), FOREIGN KEY(run_id) REFERENCES runs(id));
      CREATE TABLE IF NOT EXISTS card_index(project TEXT NOT NULL, number TEXT NOT NULL,
        run_id TEXT NOT NULL, PRIMARY KEY(project, number), FOREIGN KEY(run_id) REFERENCES runs(id));
      PRAGMA user_version=2;
    """)
    setFilePermissions(root / "state.sqlite3", {fpUserRead, fpUserWrite})
  except:
    discard sqliteClose(result.handle)
    result.handle = nil
    raise

proc close*(store: Store) =
  if store != nil and store.handle != nil:
    discard sqliteClose(store.handle)
    store.handle = nil

proc execute(store: Store, sql: string, parameters: seq[string], columns = 1): seq[seq[string]] =
  var statement: ptr Statement
  if sqlitePrepare(store.handle, sql.cstring, -1, statement, nil) != 0:
    raise newException(OmniError, "Cannot prepare campaign database operation")
  defer: discard sqliteFinalize(statement)
  for i, parameter in parameters:
    if sqliteBind(statement, cint(i + 1), parameter.cstring, cint(parameter.len), cast[pointer](-1)) != 0:
      raise newException(OmniError, "Cannot bind campaign database operation")
  while true:
    let status = sqliteStep(statement)
    if status == 100:
      var row: seq[string]
      for column in 0 ..< columns:
        let data = sqliteColumn(statement, cint(column))
        row.add(if data == nil: "" else: $data)
      result.add(row)
    elif status == 101: break
    else: raise newException(OmniError, "Campaign database operation failed")

proc validRecordId(value: string): bool =
  if value.len == 0 or value in [".", ".."]: return false
  for character in value:
    if character notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}: return false
  true

proc recordContext(kind, id: string): string =
  "Invalid " & kind & " record " &
    (if validRecordId(id): "'" & id & "'" else: "(invalid identifier)")

proc invalidRecord(context, reason: string) {.noreturn.} =
  raise newException(OmniError, context & ": " & reason & "; registry data was preserved")

proc requireKind(node: JsonNode, key: string, kind: JsonNodeKind, context: string): JsonNode =
  if not node.hasKey(key) or node[key].kind != kind:
    invalidRecord(context, "missing or invalid " & key & " field")
  node[key]

proc requireString(node: JsonNode, key, context: string, nonempty = true): string =
  result = requireKind(node, key, JString, context).getStr
  if '\0' in result or (nonempty and result.len == 0):
    invalidRecord(context, "invalid " & key & " field")

proc requireArray(node: JsonNode, key: string, elementKind: JsonNodeKind,
                  context: string): JsonNode =
  result = requireKind(node, key, JArray, context)
  for item in result:
    if item.kind != elementKind:
      invalidRecord(context, "invalid entry in " & key)

proc requireAbsolutePath(node: JsonNode, key, context: string) =
  if not requireString(node, key, context).isAbsolute:
    invalidRecord(context, key & " must be a nonempty absolute path")

proc decodeRecord(document, kind, id: string): JsonNode =
  let context = recordContext(kind, id)
  try:
    result = parseJson(document)
  except CatchableError:
    invalidRecord(context, "document is not valid JSON")
  if result.kind != JObject: invalidRecord(context, "document must be a JSON object")

proc validateProject(project: JsonNode, id: string, ownerContext = "") =
  let context = if ownerContext.len > 0: ownerContext else: recordContext("project", id)
  if project.isNil or project.kind != JObject:
    invalidRecord(context, "document must be a JSON object")
  let name = requireString(project, "name", context)
  if not validRecordId(name) or name != id:
    invalidRecord(context, "name does not match the registry identifier")
  requireAbsolutePath(project, "path", context)
  for key in ["remote", "branch", "profile", "manifest"]:
    if project.hasKey(key): discard requireString(project, key, context, false)
  for key in ["secrets_section", "display_alias"]:
    if project.hasKey(key) and not validRecordId(requireString(project, key, context)):
      invalidRecord(context, "invalid " & key & " field")
  for key in ["parallelism","model_parallelism"]:
    if project.hasKey(key) and requireKind(project,key,JInt,context).getBiggestInt notin 1..64:
      invalidRecord(context, "invalid " & key)
  if project.hasKey("proof_depth") and requireKind(project, "proof_depth", JInt, context).getInt notin 1..3:
    invalidRecord(context, "invalid proof depth")
  if project.hasKey("profile") and common.getStr(project, "profile").len > 0 and
      not validRecordId(common.getStr(project, "profile")):
    invalidRecord(context, "invalid profile field")
  if project.hasKey("manifest"):
    let path = requireString(project, "manifest", context)
    if path.isAbsolute or '\\' in path:
      invalidRecord(context, "manifest must be a relative filename")
    for component in path.split('/'):
      if component in ["..", ".git"]:
        invalidRecord(context, "manifest cannot traverse parents or Git metadata")

proc validateNativeRun(run: JsonNode, context: string) =
  if requireKind(run, "record_schema_version", JInt, context).getInt != 2:
    invalidRecord(context, "unsupported native record version")
  let native = requireKind(run, "native", JObject, context)
  if requireString(native, "protocol", context) != "omnitest-native-campaign/1":
    invalidRecord(context, "unsupported native protocol")
  discard requireString(native, "adapter", context)
  let campaign = requireKind(native, "campaign", JObject, context)
  discard requireString(campaign, "id", context)
  discard requireString(campaign, "request_id", context)
  discard requireKind(campaign, "parameters", JObject, context)
  discard requireKind(native, "bindings", JObject, context)
  let execution = requireKind(native, "execution", JObject, context)
  for key in ["repository", "output"]: requireAbsolutePath(execution, key, context)
  if execution.hasKey("argv"):
    discard requireArray(execution, "argv", JString, context)
  let adapterExecution = requireKind(native, "adapter_execution", JObject, context)
  requireAbsolutePath(adapterExecution, "repository", context)
  let argv = requireArray(adapterExecution, "argv", JString, context)
  if argv.len == 0 or argv[0].getStr.len == 0:
    invalidRecord(context, "native adapter argv must not be empty")
  for argument in argv:
    if '\0' in argument.getStr: invalidRecord(context, "invalid native adapter argument")
  if requireKind(native, "generation", JInt, context).getBiggestInt < 0:
    invalidRecord(context, "invalid native generation")
  for key in ["native_campaign_id", "plan_sha256"]:
    discard requireString(native, key, context, false)
  let ownership = requireKind(native, "ownership", JObject, context)
  for key in ["lock_path", "gate_path", "permit_path", "receipt_path"]:
    requireAbsolutePath(ownership, key, context)
  for key in ["resume_requested", "user_paused"]:
    if native.hasKey(key): discard requireKind(native, key, JBool, context)
  if run["units"].len != 0:
    invalidRecord(context, "native campaign cannot masquerade as command units")

proc validateRun(run: JsonNode, id: string) =
  let context = recordContext("campaign", id)
  if run.isNil or run.kind != JObject:
    invalidRecord(context, "document must be a JSON object")
  if requireString(run, "id", context) != id or not validRecordId(id):
    invalidRecord(context, "id does not match the registry identifier")
  let project = requireString(run, "project", context)
  if not validRecordId(project): invalidRecord(context, "invalid project field")
  requireAbsolutePath(run, "path", context)
  for key in ["source_sha", "created_at", "updated_at"]:
    discard requireString(run, key, context)
  let native = run.hasKey("native")
  let status = requireString(run, "status", context)
  if status notin ["queued", "running", "passed", "failed", "blocked", "interrupted"] and
      not (native and status in ["planned", "prepared", "paused"]):
    invalidRecord(context, "unknown campaign status")
  for key in ["complete", "execution_complete", "suites_expanded", "abandoned"]:
    if run.hasKey(key): discard requireKind(run, key, JBool, context)
  discard requireKind(run, "publication", JObject, context)
  let manifest = requireKind(run, "manifest", JObject, context)
  discard requireArray(run, "units", JObject, context)
  if run.hasKey("project_record"):
    validateProject(run["project_record"], project, context & " project snapshot")
    if common.getStr(run["project_record"], "path") != common.getStr(run, "path"):
      invalidRecord(context, "project snapshot path differs from campaign path")
  if run.hasKey("card"):
    let card = requireKind(run, "card", JObject, context)
    if requireKind(card, "number", JInt, context).getBiggestInt < 0:
      invalidRecord(context, "invalid card number")
    if not validRecordId(requireString(card, "session", context)):
      invalidRecord(context, "invalid card session")
    discard requireString(card, "results_branch", context)
    discard requireString(card, "results_repository", context)
    let inputs = requireKind(requireKind(run, "project_record", JObject, context),
                             "card_inputs", JObject, context)
    for key in ["selected", "providers"]: discard requireArray(inputs, key, JString, context)
    if inputs.hasKey("approval"):
      let approval = requireKind(inputs,"approval",JObject,context)
      if approval.hasKey("model_parallelism") and
          requireKind(approval,"model_parallelism",JInt,context).getBiggestInt notin 1..64:
        invalidRecord(context,"invalid frozen model parallelism")
    if run["project_record"].hasKey("local_revision"):
      discard requireArray(run["project_record"], "local_files", JString, context)
  if native:
    if requireKind(manifest, "schema_version", JInt, context).getInt != 2:
      invalidRecord(context, "native campaign requires a v2 manifest")
    validateNativeRun(run, context)
    return
  if run.hasKey("record_schema_version") and
      requireKind(run, "record_schema_version", JInt, context).getInt != 1:
    invalidRecord(context, "unsupported campaign record version")
  for key in ["environment", "cleanup", "publication", "workspace", "toolchains", "source"]:
    discard requireKind(manifest, key, JObject, context & " manifest")
  for key in ["prepare", "tests", "suites"]:
    discard requireArray(manifest, key, JObject, context & " manifest")
  for key in ["required", "inherit"]:
    discard requireArray(manifest["environment"], key, JString, context & " environment")
  for key in ["values", "map"]:
    discard requireKind(manifest["environment"], key, JObject, context & " environment")
  discard requireArray(manifest["cleanup"], "paths", JString, context & " cleanup")
  discard requireArray(manifest["workspace"], "ignore_paths", JString, context & " workspace")
  if run.hasKey("project_record"):
    validateProject(run["project_record"], project, context & " project snapshot")
    if common.getStr(run["project_record"], "path") != common.getStr(run, "path"):
      invalidRecord(context, "project snapshot path differs from campaign path")
  for unit in requireArray(run, "units", JObject, context):
    let unitContext = context & " unit"
    if not validRecordId(requireString(unit, "id", unitContext)):
      invalidRecord(unitContext, "invalid id field")
    if requireString(unit, "kind", unitContext) notin ["prepare", "test"]:
      invalidRecord(unitContext, "invalid kind field")
    let status = requireString(unit, "status", unitContext)
    if status notin ["pending", "dispatching", "running", "passed", "failed",
                     "crashed", "timeout", "interrupted", "blocked"]:
      invalidRecord(unitContext, "unknown unit status")
    discard requireArray(unit, "depends_on", JString, unitContext)
    if status != "blocked":
      let argv = requireArray(unit, "argv", JString, unitContext)
      if argv.len == 0 or argv[0].getStr.len == 0:
        invalidRecord(unitContext, "command argv must not be empty")
      for argument in argv:
        if '\0' in argument.getStr: invalidRecord(unitContext, "invalid command argument")
      discard requireString(unit, "cwd", unitContext)
      for key in ["timeout_seconds", "max_attempts"]:
        if requireKind(unit, key, JInt, unitContext).getBiggestInt <= 0:
          invalidRecord(unitContext, "invalid " & key & " field")
      discard requireKind(unit, "replayable", JBool, unitContext)
    let attempts = requireArray(unit, "attempts", JObject, unitContext)
    if status in ["running", "dispatching"] and attempts.len == 0:
      invalidRecord(unitContext, "active unit has no attempt")
    for attempt in attempts:
      let attemptContext = context & " attempt"
      if not validRecordId(requireString(attempt, "id", attemptContext)):
        invalidRecord(attemptContext, "invalid id field")
      if requireString(attempt, "status", attemptContext) notin
          ["dispatching", "running", "passed", "failed", "crashed", "timeout", "interrupted", "blocked"]:
        invalidRecord(attemptContext, "unknown attempt status")
      for key in ["spec_path", "result_path", "pid_path", "log_path"]:
        requireAbsolutePath(attempt, key, attemptContext)

proc putTestDirectory*(store: Store, path, identity: string) =
  discard execute(store, "INSERT OR REPLACE INTO test_directories(path,identity) VALUES(?,?)",
    @[path, identity])

proc testDirectories*(store: Store): seq[seq[string]] =
  execute(store, "SELECT path,identity FROM test_directories", @[], 2)

proc putProject*(store: Store, project: JsonNode) =
  let name = common.getStr(project, "name")
  validateProject(project, name)
  # Logical inventory fields are recalculated from the current checkouts.
  let record = project.copy
  for key in ["display_name", "index_aliases", "inventory_role"]:
    if record.hasKey(key): record.delete(key)
  discard execute(store, "INSERT INTO projects(name,document) VALUES(?,?) ON CONFLICT(name) DO UPDATE SET document=excluded.document",
    @[name, $record])

proc getProject*(store: Store, name: string): JsonNode =
  let rows = execute(store, "SELECT document FROM projects WHERE name=?", @[name])
  if rows.len == 0: return newJNull()
  result = decodeRecord(rows[0][0], "project", name)
  validateProject(result, name)

proc listProjects*(store: Store): seq[JsonNode] =
  for row in execute(store, "SELECT name,document FROM projects ORDER BY name", @[], 2):
    let project = decodeRecord(row[1], "project", row[0])
    validateProject(project, row[0])
    result.add(project)

proc putRun*(store: Store, run: JsonNode) =
  let id = common.getStr(run, "id")
  if run.isNil or run.kind != JObject:
    invalidRecord(recordContext("campaign", id), "document must be a JSON object")
  if not run.hasKey("created_at"): run["created_at"] = %nowIso()
  run["updated_at"] = %nowIso()
  validateRun(run, id)
  let indexCard = run.hasKey("card") and getBool(run, "execution_complete") and
    (common.getStr(run, "status") in ["passed", "failed"] or
     (common.getStr(run, "status") == "interrupted" and getBool(run, "abandoned")))
  # A crash cannot make a completed test eligible for a second execution.
  if indexCard: rawExec(store, "SAVEPOINT card_completion")
  try:
    discard execute(store, """INSERT INTO runs(id,project,created_at,updated_at,status,document)
      VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET updated_at=excluded.updated_at,
      status=excluded.status,document=excluded.document""",
      @[id, common.getStr(run, "project"), common.getStr(run, "created_at"), common.getStr(run, "updated_at"), common.getStr(run, "status"), $run])

    if indexCard:
      discard execute(store, """INSERT INTO card_index(project,number,run_id) VALUES(?,?,?)
        ON CONFLICT(project,number) DO UPDATE SET run_id=excluded.run_id""",
        @[common.getStr(run, "project"), $getInt(run["card"], "number"), id])
    if indexCard: rawExec(store, "RELEASE card_completion")
  except:
    if indexCard: rawExec(store, "ROLLBACK TO card_completion; RELEASE card_completion")
    raise

proc cardCompleted*(store: Store, project: string, number: int): bool =
  execute(store, "SELECT run_id FROM card_index WHERE project=? AND number=?",
    @[project, $number]).len > 0

proc getRun*(store: Store, id: string): JsonNode =
  let rows = execute(store, "SELECT document FROM runs WHERE id=?", @[id])
  if rows.len == 0: return newJNull()
  result = decodeRecord(rows[0][0], "campaign", id)
  validateRun(result, id)

proc listRuns*(store: Store, project = ""): seq[JsonNode] =
  let rows = if project.len == 0:
    execute(store, "SELECT id,document FROM runs ORDER BY created_at DESC,id DESC", @[], 2)
  else:
    execute(store, "SELECT id,document FROM runs WHERE project=? ORDER BY created_at DESC,id DESC", @[project], 2)
  for row in rows:
    let run = decodeRecord(row[1], "campaign", row[0])
    validateRun(run, row[0])
    result.add(run)

proc appendEvent*(store: Store, runId, kind: string, detail: JsonNode) =
  discard execute(store, "INSERT INTO events(run_id,created_at,kind,detail) VALUES(?,?,?,?)",
    @[runId, nowIso(), kind, $detail])

proc getNativeRun*(store: Store, project, requestId: string): JsonNode =
  let rows = execute(store,
    "SELECT run_id FROM native_requests WHERE project=? AND request_id=?", @[project, requestId])
  if rows.len == 0: return newJNull()
  result = getRun(store, rows[0][0])
  if result.kind == JNull or not result.hasKey("native") or
      common.getStr(result, "project") != project or
      common.getStr(result["native"]["campaign"], "request_id") != requestId:
    raise newException(OmniError, "Native request identity is inconsistent; state was preserved")

proc reserveNativeRun*(store: Store, run: JsonNode): JsonNode =
  ## A durable unique request binding precedes plan/prepare and every paid effect.
  validateRun(run, common.getStr(run, "id"))
  let project = common.getStr(run, "project")
  let requestId = common.getStr(run["native"]["campaign"], "request_id")
  rawExec(store, "BEGIN IMMEDIATE")
  try:
    result = getNativeRun(store, project, requestId)
    if result.kind == JNull:
      putRun(store, run)
      discard execute(store,
        "INSERT INTO native_requests(project,request_id,run_id) VALUES(?,?,?)",
        @[project, requestId, common.getStr(run, "id")])
      result = run
    rawExec(store, "COMMIT")
  except:
    rawExec(store, "ROLLBACK")
    raise
