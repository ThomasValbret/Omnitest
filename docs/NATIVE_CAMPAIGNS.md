# Native campaigns (Omnitest 0.2)

A native campaign owns its plan, business receipts, financial ledger and recovery
rules. Omnitest selects a versioned request, supervises the native adapter in a
private tmux session, retains its identities, and publishes a central execution
report. Command units, Nim suites and pytest suites keep their v1 behavior.

## The operator path

Install tmux 3.2 or newer and update Omnitest. Before updating a NimAgent checkout,
identify any historical operator recorded in the existing campaign's `owner.json`.
Do not run an indiscriminate `git pull` in that operator checkout: its original
path, revision, script and interpreter remain part of the campaign identity.
Use a discovery checkout containing `scripts/qa/omnitest_native.py` and its v2
`.omnitest.json`. The budget-continuation
change from NimAgent PR #203 is a prerequisite; it alone does not provide the
native bridge. Omnitest does not change source branches or create project
worktrees. New campaigns synchronize the configured branch by fast-forward.
Existing native campaigns retain their recorded source and historical operator
checkout; recovery does not pull a new runner.

Configure the local campaign references before its first online launch. Omnitest
inspects the explicit native evidence before synchronization. A verified
successor whose operator is the discovery checkout is adopted without advancing
that checkout, even when its remote branch has newer commits. An inconsistent or
ambiguous successor claim blocks synchronization. If that protected checkout has
only a v1 manifest or no manifest, use a separate existing checkout with the native
manifest for discovery; Omnitest preserves the original operator. A project with
no native manifest and no configured native references has no evidence from which
Omnitest can identify an external historical campaign, so configure those
references before using an online update for such a migration.

The initial adapter is delivered separately in
[NimAgent PR #204](https://github.com/ThomasValbret/NimAgentLibrary/pull/204), at
`7da7332aa7f3739bde0d8a3aa95b2b97f8516ba0`. The Omnitest CI pins that exact revision
for its real cross-repository protocol test. Its development fixture has a
completed campaign with one business failure and no live provider dependency.

For the already approved NimAgent context experiment, initialize references once:

```bash
omnitest native configure nimagent --context-parent /root/.local/state/nimagent/campaigns/live-e14d995a336d-637c77f4a098
omnitest plan nimagent
omnitest nimagent
```

The parent path above belongs to this particular VPS migration. Another host must
supply its own verified predecessor. The key-file path comes from local Omnitest
configuration (normally `/home/work/.sec/.yek`); `--key-file /absolute/path` can
select it explicitly during configuration. Initialization does not read the keys,
modify permissions, run tests, claim a predecessor, or admit any provider POST.

This explicit initializer is limited to the approved `context` experiment, 120
seconds per request, two repetitions, the named `openai-eur5-2026-12-13` allowance,
and at most 384 physical POSTs. It saves the local scope with the verified
historical operator SHA when a financial successor already exists; otherwise it
uses the current project SHA. The scope admits only that one revision.
It does not calculate a fresh provider budget. The native runner validates the
actual plan, inherited ledger, single-successor claim and one-time allowance.
The operator's historic authorization or this local scope must match before the
exact plan hash is supplied to the native live runner.

Generic adapters import a local, reviewed reference file instead:

```bash
omnitest native configure myproject --bindings /private/local-references.json
```

Its schema is `{"schema_version":1,"project":"registered-name","bindings":{...}}`.
The manifest supplies reference names; the imported file supplies typed local
values. Supported roles are financial parent and offline evidence (`kind:path`,
`path`), credentials (`kind:credentials`, `key_file`, `section`, explicit
`allow_shared_key_file`), authorization (`kind:authorization`, `path`), and budget
allowance (`kind:budget_allowance`, `id`). References and prior run snapshots are
preserved when the executable is updated.

## Requests, source and recovery

Schema v2 adds `campaigns` and `default_campaign`. Each campaign has a stable
`request_id`, protocol, adapter, adapter argv, parameters, local binding references,
backend, recovery policy and publication policy. All campaign data is inline in
the committed manifest in v2.0; external mutable campaign files are not supported.
The parser rejects unknown fields, unsupported versions and ambiguous defaults.

`omnitest project --campaign id` selects a non-default campaign. `--suite` continues
to select classic suites. A native request is unique within its registered project.
Submitting it twice retrieves the same run. Submitting a completed request returns
its outcome and retries pending publication only. `--new` does not bypass this
identity or create a budget: a successor needs its own explicitly authorized
request identity and valid native lineage.

`plan` may create a durable planned run and native plan, but never submits it for
live execution. The service only recovers native runs previously submitted by a
launch command. An intentionally paused run requires explicit `resume`; scanning,
restarting the service or invoking the short command does not cancel that pause.
Financial or identity conflicts remain blocked until their actual precondition
is resolved. The service does not turn them into a new request.

Discovery and native execution have separate paths. The original native
`owner.json.repository`, interpreter, script, parameters and output remain valid
requirements when adopting a historical campaign. Matching only a Git SHA is not
sufficient. If a financial parent already names a successor, the adapter verifies
and adopts that successor rather than deleting the claim or allocating another
child. A live historical process is observed in place; it is not moved into tmux.

## Real tmux supervision

New starts and safe native resumptions run an Omnitest controller inside a real
pane, using a private socket under the state directory and deterministic session
name. The personal tmux configuration is ignored. The pane runs the controller;
its creation is not a successful test result.

Before creating a session, Omnitest plans or observes the native identity without
preparing or launching paid work. An already active historical campaign is
reported as `origin: external`; observation creates no tmux session and does not
claim an unverified legacy PID. `--wait` follows its receipts in place. If it
finishes, finalization preserves that session-free history. A later safe native
resume uses tmux for the same campaign, output and financial history.

Durable generation-specific permits precede live work. A gate coordinates permit
revocation and the native lifetime lock. The bridge obtains ownership and writes
its PID/boot-ID/start-time receipt before entering the live runner, and retains
ownership while native descendants can still issue work. A controller crash does
not authorize a second native process. Reconciliation checks live identities and
business receipts before considering native resume. Foreign sessions and recycled
PIDs are not adopted or killed.

```bash
omnitest status nimagent --json
omnitest attach nimagent
omnitest logs nimagent --follow
omnitest stop nimagent
omnitest resume nimagent --wait
```

`attach` joins a verified session. Normal tmux detach leaves execution running.
Historical processes without a session are reported honestly. `logs` streams the
typed public native observation; raw native logs remain private, including after
key rotation. The adapter's targeted stop coordinates its controller and workers;
it does not close the budget lineage. No command uses a global tmux `kill-server`.
An interruption during `stop` retains the stop request. If native termination
cannot be confirmed, the run stays interrupted and no replacement runner is
started; repeat `omnitest stop <project>` to verify the stop. A confirmed pause
remains paused until an explicit `resume`.

Tmux survives client/SSH disconnection while the host is alive. Automatic recovery
after a host restart needs the existing user service:

```bash
omnitest service install --enable --linger
```

Without that service, the next `omnitest nimagent` reconciles the submitted run.
A simulated boot identity in a test is not a physical reboot or power-loss test.

## Credentials and financial authority

For a native manifest, Omnitest's control environment contains only the baseline
PATH/home/locale variables. It does not interpret `.yek`, import project keys into
the tmux server, or use arbitrary remote environment mappings. NimAgent's own
reader selects only NimAgent/NimAgentLibrary, including its legacy section syntax.
Plan, prepare and read-only status do not load provider keys.

`doctor` checks local reference metadata and executable availability. Its native
environment section explicitly reports `credentials_checked:false`; finding a
file is not an API-key validation. Classic manifests keep the existing `.yek`
isolation and diagnostics.

NimAgent is the sole admission authority for physical POSTs. Omnitest does not
maintain a second spend counter. A request sent without its final receipt keeps
its native reservation and uncertainty. Reconnection, key rotation, a fresh
session, an Omnitest update or `--new` cannot erase that accounting or apply the
named allowance again. The native plan fixes the providers and models; Omnitest
never substitutes an unavailable model.

## Protocol and outcomes

The adapter receives separate `--request <file>` and `--response <file>` arguments.
Files are private and atomically written. Responses use
`omnitest-native-campaign/1`, echo the transport request, operation and adapter,
and bind the run, native campaign, source and plan. Mutating operations also echo
the stable idempotency key. Unknown versions, inconsistent identities, missing or
corrupt responses refuse the action and retain evidence. Process output is never
parsed as state and an exit code alone is not a business outcome.

Operations are describe, plan, prepare, start, status, reconcile, resume, stop,
export and publish. Capabilities are declared individually as booleans. Missing
capabilities are refused. Status only reads native state, including SQLite in
read-only mode; reconciliation is a separate operation. An adapter with
`recovery:none` never receives an implicit business replay after interruption.

Results preserve separate dimensions: execution, harness qualification, model
results, financial state, and publication at each destination. For the NimAgent
pilot, `--wait` uses **qualified execution**, without inventing a model-quality
threshold. A qualified complete run can have model failures. The counts remain
visible in JSON, Markdown and JUnit metadata. Submission without `--wait` reports
submission only. Unknown token/cache measurements stay null rather than zero.

## Independent publication outboxes

NimAgent exports and publishes its verified bundle on `qa/live-campaigns`, under
`campaigns/<native-id>/`. Omnitest publishes a selected execution projection to
`results`, under `runs/<run-id>/`. It never recursively copies native private data,
raw requests, credentials, the ledger database or logs.

A completed execution report can be published while native transport is pending.
Its content is sealed. Subsequent destination receipts use separate immutable
snapshots under `native-publications/<run-id>/<fingerprint>/`. Publication retries
perform export/publish only, verify remote Git blobs and reconcile lost ACKs. They
do not start or resume inference. Both publishers retain their own destination.

`--no-publish` disables both destinations. An adapter without a verified way to
disable its own publication is rejected before live work. Changing a publication
policy does not retroactively alter an already submitted request. Paused and
recoverable runs have provisional local reports; these do not occupy a final
remote run path. Native terminal failures and blocks are publishable outcomes.

## Examples and scope

`examples/` contains validated argv, Nim, pytest and native NimAgent manifests.
NimFactory's opaque campaign does not gain native recovery merely because it has
a planning flag; use explicit command semantics until its own runner exposes a
safe resume contract. Talevyr's collectable tests use pytest, while unittest and
browser recipes remain explicit commands. An authorization for NimAgent does not
extend to those projects.

The validation suite uses real tmux and Omnitest processes, local Git remotes and
offline native fixtures. Native adapter tests also exercise the real NimAgent
formats and controlled local workers. Development tests do not consume provider
budget. A successful local/CI recipe does not assert that the VPS was upgraded,
its historic files exist, or its real keys/providers were exercised.
