# Implementation contract

Linux first. Manifest campaigns use an existing checkout and the configured results branch.
[Numbered cards](FICHES.md) use isolated project copies by default, support non-Git
projects, run test units in tmux, and may create a results branch. Their SQLite index
records a completed test and its number in the same transaction. A failed preparation
can be retried. A complete failure adds a sealed errorcard.json to the report bundle.
All runtime source is Nim except the pytest event/collection adapter. Use standard Nim
libraries and libsqlite3 via a small local binding; no Nimble dependency download.

## Module responsibilities

- `plans.nim` prepares recipes in private state, validates the selected plan, revision and generated arguments, and submits a single explicitly approved card. The project runner owns live credentials, accounting and replay protection.
- `cardspec.nim` and `cards.nim` parse and schedule contracts and resolve test workspaces.
- `providers.nim` and `cardkeys.nim` select credentials by project and provider.
- `github.nim` supplies the GitHub HTTPS authentication fallback.
- `updates.nim` checks campaign ownership and synchronizes registered projects independently of the executable. It shares fast-forward checks with interactive recipe cards.
- `selfupdate.nim` checks the source checkout's upstream, builds a pinned commit with
  a private Git index, verifies the candidate and atomically replaces the executable.
  Update runs before opening campaign state. It only permits fast-forward merges.
- `common.nim`, `storage.nim`: durable files, locks, process identities and SQLite storage.
- `src/omnitest.nim`: CLI, background supervisor and user service installation.
- `manifest.nim`, `environment.nim`, `adapters/omnitest_pytest.py`: project contracts, isolated profiles and language adapters.
- `yek.nim`: read-only project secret sections from the configured `.yek` file.
- `selection.nim`, `diagnostics.nim`: consistent project/history selectors and independent readiness diagnostics.
- `projects.nim`, `publisher.nim`: checkout management and central report publication.
- `runtime.nim`: detached controllers, workers, process recovery and campaign scheduling.
- `cache.nim`: explicit preparation caching with input and output checks.
- `campaign_protocol.nim`, `native_bindings.nim`: versioned native transport and locally owned references.
- `native_runtime.nim`, `backends/tmux.nim`: native request ownership, private sessions and receipt-based recovery.
- `native_projection.nim`, `native_publication.nim`: typed public outcomes and independent publication outboxes.
- `adapters/nimagent.nim`: explicit, bounded initialization of the approved context migration.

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
Missing known config fields are completed in memory. Preserve unknown fields and explicit
empty/false choices. Validate before saving; never reset malformed configuration or state.
`LockBusyError` is an `OmniError` subtype only for lock contention (EAGAIN/EWOULDBLOCK).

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
Validate stored record shapes before use; malformed records produce a targeted error without
printing or deleting their contents. An invalid project path must never fall back to cwd.

## Selection and diagnostics API

`registeredProject(store, selector): JsonNode` prefers exact stored names, then unique case-insensitive
names, then the documented NimAgent alias, then checkout paths. Ambiguity is an error with choices.
`projectByName(root, store, selector, refresh = true)` quietly rescans only after registered matching fails.
`selectRun(root, store, selector)` preserves exact run IDs and applies the same project selectors to history.
Do not rename stored profiles or runs when normalizing a selector.
`diagnoseProject(root, project, checkPrograms = true): JsonNode` combines repository, manifest,
environment, command and version checks. With false, inventory only: no project command probes.
`inspectEnvironment` can report `.yek` presence without a manifest, with requirements_checked=false.
Invalid manifests still produce diagnostics and never become executable fallback plans.
Redact diagnostic JSON string values recursively, never its serialized syntax or booleans.

## Manifest and environment API

`loadManifest(path: string): JsonNode` reads a regular file through one nonblocking descriptor,
validates versions 1/2 and normalizes defaults. Special files must not hang or become absent-file fallbacks.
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
The initial root is the parent of the installation. Explicit roots take priority.
Configured folder suffixes also register local projects before their first commit.
Online discovery preserves historical NimAgent operators even when a native manifest
is missing. An offline inventory never fetches a remote.
`projectAvailability(project): JsonNode` reports status, reason, hint, runnable, syncable, head_sha and branch.
Discovery refreshes existing entries and retains unavailable ones with their diagnostics.
Keep distinct physical records for diagnosis with `--all`. Project lists and bulk operations use
one primary checkout per origin. Exclude linked worktrees, registered test directories and stale
paths from that selection. A short display alias does not change stored IDs or profiles.
Ordinary and recipe cards use a detached test copy under the installation by default.
Resolve an explicit `branch` or `version` first. Otherwise use main, falling back to the
repository's default branch. Fetch references without merging into the registered checkout.
Keep the card source, tested source and publication branches independent. Record the
resolved SHA and check the same source reference and commit when approving a recipe.
Preserve existing in-place plan receipts and explicit test directory choices.
Only a proven physical identity can reattach a moved checkout to its existing alias/profile.
Never disable Git ownership checks, remove worktrees, or guess relocation from repository URLs.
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

`createRun(root: string, store: Store, project: JsonNode, manifest: JsonNode, sha: string, card: JsonNode = nil): JsonNode`.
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

Native campaigns have an additive v2 storage format and a unique project/request
mapping. `native.adapter_execution` identifies the pinned protocol bridge;
`native.execution` identifies the original native operator, interpreter, argv and
output. Never substitute discovery paths or caller environment for historical
execution evidence. Planned requests are not submitted. Native resume requires a
positive adapter reconciliation decision and a generation-specific owned permit.
Deliberate pauses and financial conflicts do not become automatic service retries.

The protocol passes separate request/response files and validates every known
identity. Public native metadata is an allowlist; delegated credentials never
enter the generic environment reader. The native runner remains the sole ledger
authority. Core code must not infer success from tmux creation or process exit.
See [NATIVE_CAMPAIGNS.md](NATIVE_CAMPAIGNS.md) for the concrete v2 contract and CLI.

Central final execution reports are immutable. Native destination receipts have
independent immutable paths under `native-publications/<run-id>/<fingerprint>/`.
Publication-only retries cannot call native start/resume. A disabled native
publication policy requires its declared capability before live execution.

End-to-end fixtures must test same-checkout integrity, two-language execution, child crash + continue,
controller kill + resume, timeout process group cleanup, environment separation, source drift,
pending publication retry, idempotent publish to a local bare remote's existing results branch,
and clean paths retaining unrelated untracked files. Do not require external APIs or secrets.
