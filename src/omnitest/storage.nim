## Minimal prepared-statement binding keeps Omnitest independent of Nimble downloads.
import std/[json, os]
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
    rawExec(result, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")
    rawExec(result, """
      CREATE TABLE IF NOT EXISTS projects(name TEXT PRIMARY KEY, document TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS runs(id TEXT PRIMARY KEY, project TEXT NOT NULL,
        created_at TEXT NOT NULL, updated_at TEXT NOT NULL, status TEXT NOT NULL,
        document TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS runs_project ON runs(project, created_at DESC);
      CREATE TABLE IF NOT EXISTS events(seq INTEGER PRIMARY KEY AUTOINCREMENT,
        run_id TEXT NOT NULL, created_at TEXT NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL);
      PRAGMA user_version=1;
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

proc execute(store: Store, sql: string, parameters: seq[string]): seq[string] =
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
      let data = sqliteColumn(statement, 0)
      result.add(if data == nil: "" else: $data)
    elif status == 101: break
    else: raise newException(OmniError, "Campaign database operation failed")

proc putProject*(store: Store, project: JsonNode) =
  let name = common.getStr(project, "name")
  if name.len == 0: raise newException(OmniError, "Project name is required")
  discard execute(store, "INSERT INTO projects(name,document) VALUES(?,?) ON CONFLICT(name) DO UPDATE SET document=excluded.document",
    @[name, $project])

proc getProject*(store: Store, name: string): JsonNode =
  let rows = execute(store, "SELECT document FROM projects WHERE name=?", @[name])
  if rows.len == 0: return newJNull()
  parseJson(rows[0])

proc listProjects*(store: Store): seq[JsonNode] =
  for row in execute(store, "SELECT document FROM projects ORDER BY name", @[]): result.add parseJson(row)

proc putRun*(store: Store, run: JsonNode) =
  let id = common.getStr(run, "id")
  if id.len == 0: raise newException(OmniError, "Campaign id is required")
  if not run.hasKey("created_at"): run["created_at"] = %nowIso()
  run["updated_at"] = %nowIso()
  discard execute(store, """INSERT INTO runs(id,project,created_at,updated_at,status,document)
    VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET updated_at=excluded.updated_at,
    status=excluded.status,document=excluded.document""",
    @[id, common.getStr(run, "project"), common.getStr(run, "created_at"), common.getStr(run, "updated_at"), common.getStr(run, "status"), $run])

proc getRun*(store: Store, id: string): JsonNode =
  let rows = execute(store, "SELECT document FROM runs WHERE id=?", @[id])
  if rows.len == 0: return newJNull()
  parseJson(rows[0])

proc listRuns*(store: Store, project = ""): seq[JsonNode] =
  let rows = if project.len == 0:
    execute(store, "SELECT document FROM runs ORDER BY created_at DESC,id DESC", @[])
  else:
    execute(store, "SELECT document FROM runs WHERE project=? ORDER BY created_at DESC,id DESC", @[project])
  for row in rows: result.add parseJson(row)

proc appendEvent*(store: Store, runId, kind: string, detail: JsonNode) =
  discard execute(store, "INSERT INTO events(run_id,created_at,kind,detail) VALUES(?,?,?,?)",
    @[runId, nowIso(), kind, $detail])
