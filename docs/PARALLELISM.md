# Two independent cooperative capacities (Omnitest 0.7.1)

By default Omnitest retains the per-project mutex, task prerequisites and FIFO
card queue. Explicit independent cohorts are the exception described below.
Different projects can execute while a model campaign is running.
The operator configures two independent pools in the **same local state
directory**, not the remote card:

```sh
omnitest set max_parallelism 4
omnitest set max_model_parallelism 10
omnitest config nimagent parallelism 1
omnitest config nimagent model_parallelism 10
omnitest config nimml parallelism 1
```

- **Test capacity:** `max_parallelism` (1–64, default 64). Ordinary
  manifest/card and non-model recipes reserve their configured project
  `parallelism` slots (1–64, default 1), except independent cards which
  use their exact declared test width. A preparation unit reserves one
  test slot and zero model slots. Width is cooperative internal command
  capacity; dependent units remain serial.
- **Model capacity:** `max_model_parallelism` (1–64, new default 10).
  Each approved model recipe reserves **one test slot** and its declared
  model worker width. Exhaustion of the model pool cannot consume the
  remaining test capacity. `model_parallelism` (1–64) is the local
  project ceiling; a declaration cannot raise it or the global cap.
  If unset, the former project `parallelism` value is the compatibility
  ceiling. Neither pool is a per-provider rate limit or a count of total
  billable API calls.

For example, 10 model workers in NimAgent use (test=1, model=10); NimML
with ordinary width 1 can use (test=1, model=0) simultaneously. A second
model recipe waits when the model quota is exhausted, without reserving
a test slot during its wait.

## Recipe declaration and migration

New recipes use the explicit field in the recipe object:

```json
{
  "runner": "scripts/qa/campaign_catalogue.py",
  "providers": ["ollama"],
  "budget_required": true,
  "parameters": {"parallelism": 10},
  "required_model_parallelism": 10
}
```

The example illustrates resource fields; the actual project's recipe
must also include its necessary arguments and credentials contract.
The declaration is the exact grant for the model worker pool, not an
override of runner settings. The runner must enforce its own frozen
model concurrency within that grant. A model recipe is an explicit
`required_model_parallelism` declaration (also valid with no named
provider, e.g. a local model), or a recipe with a nonempty `providers`
list. Existing provider recipes using `required_parallelism` (including
the historical NimAgent catalogue cards) are automatically interpreted
as model grants. Both declarations together are refused. For model
recipes without either declaration, use the configured model ceiling.
For a non-model recipe, `required_parallelism` retains its ordinary
minimum worker grant semantics (exact width for independent cards).
There is no guessing from parameters.

Omnitest checks the requested grant against the local project ceiling
and global cap before preparation and again before approval; approved
runs freeze their actual model width. Interactive review shows both
dimensions. No model calls are authorized by setting a capacity.
Preparation and generator run locally as before, and cannot authorize
paid work. Other project settings and approval semantics are unchanged.

Migration from 0.7.0: existing configurations lacking `max_model_parallelism`
obtain `min(10, max_parallelism)` in memory without rewriting files on
read, then save independently on the next configuration write. Existing
`parallelism` remains the fallback project model ceiling until
`model_parallelism` is explicitly set. A frozen historical run without
the new approved model grant retains its original ordinary capacity on
resume; do not rewrite its plan, run record or historical results.
Update once existing campaigns finish and avoid mixing worker binaries:
old model workers occupy the old test pool and do not hold model leases.
If an old run currently reserves all ten ordinary slots, temporarily
raising the ordinary cap by one makes room for a one-slot test; this
is not a separate model cap for old workers.

## Admission, environment, recovery and reports

Both pools are atomically acquired under a single capacity gate, using
independent OS flock slot files. Admission is all-or-nothing; failed
attempts release any temporarily acquired resources. The original test
slot names are preserved. Waiting does not spend the command execution
deadline. Lowering a cap does not revoke running leases; admission
counts all old leases, including those above the new ceiling. A frozen
request larger than the current cap is refused before execution.

Worker environment:

| Variable | Meaning |
|---|---|
| `OMNITEST_TEST_PARALLELISM` | Actual test slot grant |
| `OMNITEST_MODEL_PARALLELISM` | Actual model-worker grant (0 for ordinary units) |
| `OMNITEST_PARALLELISM` | Backward-compatible grant: model width for an approved model recipe, otherwise ordinary test width |
| `OMNITEST_CAPACITY_FDS` | All inherited lease descriptors, both pools |
| `OMNITEST_TEST_CAPACITY_FDS` | Test lease descriptors |
| `OMNITEST_MODEL_CAPACITY_FDS` | Model lease descriptors (empty for ordinary units) |

A cooperating runner that spawns independent owned process groups must
forward **all** the descriptors (e.g. POSIX Python `pass_fds`) when starting
children; close, never explicitly unlock them. This preserves ownership
after controller failure. Existing NimAgent catalogue workers read
`OMNITEST_PARALLELISM` and forward `OMNITEST_CAPACITY_FDS`, so no
change to their old cards or runtime is needed.

Status JSON and reports distinguish `parallelism` (test width) and
`model_parallelism` (model width); attempts also expose capacity wait
time. Historical reports are not rewritten. Existing workers and
predecessor relationships are not restarted or modified by settings.

The model quota is a cooperative **concurrent model worker contract**,
not an HTTP interceptor or a sandbox: a runner that violates its grant
can issue more calls. Ordinary commands with undeclared model use are
not metered; use an approved model recipe for such work. Native adapter
controllers still use their own distinct ownership protocol and are
not enrolled in these ordinary/recipe pools. Different hosts/state
directories do not share capacity.


## Independent approved recipe cohorts

An inline recipe may explicitly declare `"independent": true` together
with one explicit width declaration: `required_model_parallelism` for
a model recipe (or legacy `required_parallelism` with providers), or
`required_parallelism` for an ordinary recipe. The two-phase approval
requires a detached, card-specific Git checkout distinct from the
registered directory. Manual in-place plans cannot opt in.

Each card retains its own plan hash, approval, budget, controller, worker,
output, stop/recovery identity and report. The exact grant is bounded by
the appropriate project and global ceilings. Model cards reserve one
test slot each, regardless of model grant; ordinary independent cards
reserve their declared test width and no model slots.

Consecutive independent cards of the same selected batch run concurrently
when both physical host pools have capacity. For example, with two test
slots and ten model slots, two model cards requiring eight and two model
workers can overlap. An ordinary cohort can likewise split ten test slots
into widths eight and two, with no model workers. An ordinary card before
a cohort remains a prerequisite; an ordinary card after waits for each
member. Each plan requires explicit approval. A later interactive `run`
may admit higher-numbered independent cards into an already running,
isolated cohort. Use `--latest` to select only the latest eligible card.
Ordinary cards, incomplete predecessor barriers, stopped/resumable plans
and campaigns without a live controller still prevent this admission.
The operator must separately approve every new plan. Execution locks for independent
plans are bound to their actual private checkout. Already approved
campaigns and their frozen grants are not rewritten.

A ready, independent card starts its detached controller immediately after
its own approval and durable submission, even while the next plan is being
prepared or awaiting confirmation. Admission still respects both capacities.
A refused subsequent plan never cancels the preceding approval. Cards with
an incomplete FIFO predecessor still wait for that predecessor, and ordinary
cards retain the original batch dispatch. No additional confirmation is
inferred from a preceding approval.


## On-demand named resources, independent of test execution

The test-worker pool controls **tests**, not in-flight API calls, GPUs or
other external services. An operator can configure separate, named pools:

```sh
omnitest set max_parallelism 20
omnitest config atlas parallelism 20
omnitest set resource_limit inference-ollama=10
omnitest lease inference-ollama --check
```

These example limits are independent. Named resource limits are 1–64 and
`NAME=unset` removes the limit; an undefined pool cannot be acquired.
Lowering a limit does not revoke active leases and new acquisitions count
all existing leases, including slots above the lowered capacity.

A cooperating worker acquires a named resource only while it actually needs
it. Ordinary workers receive the executable and state arguments in
`OMNITEST_LEASE_EXE` and `OMNITEST_LEASE_STATE`. A language-independent
subprocess protocol is:

1. Spawn that executable with `--state STATE lease NAME --wait-seconds N`
   (0–300 seconds) and piped stdin/stdout.
2. Wait for one stdout line, exactly `granted`, before using the resource.
   Exit 75 indicates capacity timeout; an unconfigured pool is an error.
3. Keep the subprocess's stdin open while using the resource. Close it
   after the operation to release, even if the operation failed. On
   cancellation terminate the helper; if the caller dies its pipe closes.

The helper holds an OS lock rather than a PID or mutable counter. Distinct
resource names and the test-worker pool never borrow each other's slots.
This protocol is cooperative and shared only by the same state directory.
A provider's actual policy, remote concurrency, rate limits and accounting
are not controlled by Omnitest. Use the same name for all calls sharing a
provider/account quota; uncooperative or old runners cannot be counted.
Native adapter controllers are not automatically enrolled.

The model-worker grant above still limits workers in a recipe; a named lease is
only held during an actual call, and is intentionally independent of both worker
pools. Increase the worker grant separately if you want more active agents than
simultaneous calls. Historical model-worker-only recipes do not use named leases.
