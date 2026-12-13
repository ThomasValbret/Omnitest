# Implementation contract

Linux first. One existing checkout per project, no automatic branch or worktree creation.
Reports go to the central configured Git repository's existing `results` branch.
All runtime source is Nim except the pytest event/collection adapter. Use standard Nim
libraries and libsqlite3 via a small local binding; no Nimble dependency download.

## Module responsibilities

- `common.nim`, `storage.nim`: durable files, locks, process identities and SQLite storage.
- `src/omnitest.nim`: CLI, background supervisor and user service installation.
- `manifest.nim`, `environment.nim`, `adapters/omnitest_pytest.py`: project contracts, isolated profiles and language adapters.
- `yek.nim`: read-only project secret sections from the configured `.yek` file.
- `projects.nim`, `publisher.nim`: checkout management and central report publication.
- `runtime.nim`: detached controllers, workers, process recovery and campaign scheduling.
- `cache.nim`: explicit preparation caching with input and output checks.

All modules live in `src/omnitest/`. Prefer JsonNode records at boundaries.
All public errors use `OmniError` from common and contain no secret values.

## common API

`stateRoot(): string` reads OMNITEST_HOME or ~/.local/state/omnitest.
`ensureState(root: string)`, `loadConfig(root): JsonNode`, `saveConfig(root, config)`.
`readJson(path: string): JsonNode`, `writeJson(path: string, value: JsonNode)` (atomic and synced).
`newId(prefix = "run"): string`, `nowIso(): string`, `digest(text: string): string`.
`runCmd(argv: seq[string], cwd = "", env: StringTableRef = nil, timeoutSec = 120): tuple[output: string, code: int]`.
`checkedCmd(argv, cwd = "", env = nil, timeoutSec = 120): string`.
`acquireLock(path: string): cint` raises on contention; `releaseLock(fd: cint)`.
`processIdentity(pid: int): string`, `identityAlive(identity: string): bool`.
`safePath(base, relative: string): string` rejects absolute/traversal/symlink paths.
`getStr(node, key, fallback = ""): string`, `getInt(node, key, fallback = 0): int`,
`getBool(node, key, fallback = false): bool`, `strings(node): seq[string]`.

Config JSON: `roots` array, `results_repository` string, `results_branch` default results,
`scan_seconds` integer, `auto_publish` boolean, `secrets_file` default `/home/work/.sec/.yek`
(empty disables it, a missing field uses that default for existing configurations).
Profiles are root/profiles/<name>.json.

## storage API

`type Store = ref object` opaque SQLite handle.
`openStore(root: string): Store`, `close(store)`.
`putProject(store, project: JsonNode)`, `getProject(store, name: string): JsonNode` (null if absent),
`listProjects(store): seq[JsonNode]`.
Project: name, path (absolute checkout), remote, branch, profile, manifest (relative filename).
`putRun(store, run: JsonNode)`, `getRun(store, id: string): JsonNode` (null if absent),
`listRuns(store, project = ""): seq[JsonNode]` newest first.
`appendEvent(store, runId, kind: string, detail: JsonNode)`.
Runs are JSON documents with id, project, path, source_sha, status, created_at, updated_at,
manifest (frozen object), profile_version, environment_fingerprint, secrets_fingerprint,
units array, publication object. Both environment fingerprints stay local and contain no raw values.
Execution changes are serialized by a per-project OS lock; reload the run after acquiring it.
Workers write atomic files instead of accessing SQLite. CLI publication bookkeeping must reread the current run.
`execution_complete` marks resolved test execution; `complete` marks the end of the current controller pass.
An interrupted run may have complete=true and execution_complete=false and remain resumable.

## Manifest and environment API

`loadManifest(path: string): JsonNode` validates version 1 and normalizes defaults.
`initialUnits(manifest: JsonNode): seq[JsonNode]` returns prepare + command tests (not suites).
`expandSuite(suite: JsonNode, projectPath: string, env: StringTableRef, runDir: string): seq[JsonNode]`.
`defaultManifest(projectPath, name: string): JsonNode` for init.
`buildEnvironment(root: string, project: JsonNode, manifest: JsonNode): StringTableRef`.
`snapshotEnvironment(root, project, manifest, strict = true): EnvironmentSnapshot` reads the
profile and selected `.yek` section once and returns the effective env plus redaction secrets.
Keep this snapshot in memory only. Workers fingerprint and execute the same snapshot.
`profileVersion(root: string, name: string): string`.
`environmentFingerprint(root: string, project: JsonNode, manifest: JsonNode): string` freezes the effective environment locally.
`environmentFingerprint(env: StringTableRef): string` hashes an already assembled snapshot.
`secretsFingerprint(secrets: seq[string]): string` hashes the redaction set independently of baseline variables.
`importEnvironment(root: string, project: JsonNode, manifest: JsonNode): JsonNode` imports declared names and the documented baseline whitelist.
`checkEnvironment(root: string, project: JsonNode, manifest: JsonNode): JsonNode` only presence/missing names
and `secrets_source` metadata (path, status, canonical section, available variable names).
`secretValues(root: string, project: JsonNode, manifest: JsonNode): seq[string]` for local redaction only.
`redact(text: string, secrets: seq[string]): string`.

`projectSecrets(root, project): ProjectSecrets` selects by the locally registered project name,
ignoring case and equating only `nimagent` with `nimagentlibrary`. Variable names become uppercase.
All selected values override other layers and participate in redaction, including undeclared names.
Never import `.yek` values into profiles, manifests, SQLite records or reports. `env import` stays
an explicit shell import. Reject duplicate normalized sections/variables and malformed input with
value-free diagnostics. Read regular files only and never execute or interpolate their contents.
Changes in another section's values do not change this project's environment fingerprint.
Log display checks the frozen redaction fingerprint before using the same snapshot to redact;
block display if historical values are no longer available for masking. Legacy runs without a
redaction fingerprint fall back to their full environment fingerprint.

Manifest: schema_version=1, name, environment={profile, required:[], inherit:[], values:{}, map:{}},
prepare:[unit], tests:[unit], suites:[suite], cleanup:{paths:[]}, publication:{enabled:true}.
Unit: id, argv:[], cwd='.', depends_on:[], timeout_seconds=300, max_attempts=1,
replayable=true, kind='prepare'|'test', status='pending', attempts:[], optional=false.
Prepare may include cache_inputs:[] and cache_outputs:[]; both are required to opt into caching.
Missing outputs, changed inputs, command executable or effective environment invalidate that cache.
Suite: id, adapter='pytest'|'nim', paths:[], argv (pytest invocation prefix), depends_on:[],
timeout_seconds, granularity='case'|'file', replayable, max_attempts.
Nim: compiler='nim', flags:[]; expand into one compile-and-run command per file with output/nimcache
inside runDir (outside checkout), respecting imports and cwd. Pytest uses a small structured
collection adapter; preserve nodeids and group by file when requested.

## Project/Git API

`discoverProjects(root: string, store: Store, quiet = false): seq[JsonNode]` registers Git checkouts
under configured roots, directly or below arbitrary intermediate directories. Stop descending at
a checkout and exclude technical environment/cache directories, including `.sec`. Preserve existing aliases/profiles;
optional valid manifest names take priority for new records, and name collisions get stable suffixes.
Both `discover` and `projects` rescan. Their `--root` option persists the selected workspace root.
The fresh default root prefers `/home/work` when present; `install.sh` configures it explicitly.
`addProject(root: string, store: Store, url, name: string): JsonNode` single clone if needed.
`registerPath(root: string, store: Store, path, name: string): JsonNode` existing Git checkout.
`syncProject(root: string, project: JsonNode): tuple[sha: string, manifest: JsonNode]`:
resolve remote ref -> attempt single manifest download at SHA -> fetch/ff-only existing checkout ->
verify/load that same manifest. Offline behavior explicit, no silent stale success.
`projectSnapshot(project: JsonNode): string` fingerprint HEAD + tracked/untracked relevant tree;
ignore only declared cleanup/output paths and Git metadata; no source changes while a run is active.
`currentSha(project: JsonNode): string`.
`cleanProject(project: JsonNode, manifest: JsonNode)` only declared generated paths, never blanket reset/clean.

## Runtime API

`createRun(root: string, store: Store, project: JsonNode, manifest: JsonNode, sha: string): JsonNode`.
`runCampaign(root: string, runId: string): int` opens own Store, holds per-project lock, resumes.
`workerMain(root: string, specPath: string): int` independent attempt process, writes pid + final result.
`startDetached(root: string, runId: string): int` starts same binary __run detached from terminal.
CLI internal commands: `__run <run-id>`, `__worker <spec-path>`.
`recover` must reconcile durable worker result before re-running. Unfinished worker alive -> wait.
Worker-level locks and process identity prevent concurrent attempts after controller death.
`serve` scans discovery + pending runs periodically; no automatic testing of new
code unless a campaign was explicitly submitted. Service may resume already authorized campaigns.
Terminal statuses: passed, failed, blocked, interrupted; publication status separate pending/published.
Result after unknown interruption may be retried only if replayable and max_attempts permits.
Continuing independent units after a crash must keep campaign failed. Required skipped/blocked is not pass.
Finalization is resumable separately from test execution: a crash before cleanup/publication cannot authorize a rerun.

## Report/publisher API

`writeReports(root: string, run: JsonNode): string` creates sanitized report directory (JSON/Markdown/JUnit).
`publishRun(root: string, run: JsonNode): JsonNode` publication status object, retryable offline.
No local results branch, clone, worktree or switching the tested branch. Git plumbing with a
temporary index in state and fetched result objects is acceptable; never stage the source index.
Publish only generated report allowlist. Run ID path is immutable and duplicate checks idempotent.
Configuration chooses results repository; default setup for this user's installation is
https://github.com/ThomasValbret/Omnitest.git branch results (branch already exists).

## Validation

End-to-end fixtures must test same-checkout integrity, two-language execution, child crash + continue,
controller kill + resume, timeout process group cleanup, environment separation, source drift,
pending publication retry, idempotent publish to a local bare remote's existing results branch,
and clean paths retaining unrelated untracked files. Do not require external APIs or secrets.
