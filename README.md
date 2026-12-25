# NimAgentLibrary — experimental records

This archive contains published experimental records. It contains no added
recommendation, comparative judgement, project roadmap, or assessment of which
configuration should succeed. Task prompts and oracle assertions define measured
tasks; historical technical labels are preserved without assigning preference.

## Open these first

* data/inventory.json: snapshot and coverage counts.
* data/runs.csv: one published Omnitest execution. The run_status is the
  campaign runner's exit state, not the success rate of its individual cells.
* data/trials.csv: one row per planned comparison cell (including blocked and
  indeterminate cells). Columns keep their original names where possible.
* data/harnesses.csv and data/harnesses.jsonl: one row per distinct
  revision/case/configuration, with original descriptor flags, limits and
  observed harness fingerprints. The extra harness_id includes requested
  placement, ranking, editor mode and effort mode where recorded. It does not
  encode an outcome or model. Case is part of the key because shared factories
  may attach different tools and prompts by case.
* data/within-campaign-configuration-axes.json: actual differing recorded
  fields and harness IDs, no comparison of outcomes.
* data/constructors.jsonl and data/shared-factories.jsonl: executable source
  extracts from the historical revisions. Full deduplicated source objects
  are in sources/code-objects-*.zip, and data/source-index.jsonl maps revision,
  relative source path, blob SHA and archive. A code object's name is the Git
  blob SHA. Extract a source object using its archive and blob SHA.
* data/cells/*.jsonl: all original per-cell observation fields, including
  nested layout_by_stage, effective placements, manifest IDs, tool/repair
  diagnostics and usage. Each line also carries harness_id and trial_id.
* runs/.../evidence/.../3/catalogue-trajectories.jsonl.gz: original published
  line-oriented trajectories, including staged machine/events/context manifests
  where present. These are published projections, not guaranteed unredacted
  provider request/response messages.
* data/declarations/*.json and data/declared-configurations.jsonl: card/source
  declarations when per-cell records were not published; not outcome records.
* data/cards-without-published-run.json: cards whose run wasn't in the frozen
  results ref. Absence of publication is not proof of no execution.
* legacy/*.zip: heterogeneous historical records. data/legacy-file-manifest.jsonl
  gives original paths and SHA-256; data/legacy-trials.jsonl catalogs receipts
  and plan jobs (record_type distinguishes them). Identical content may occur
  at more than one historical path: source_blob_sha is a duplicate indicator.
  data/legacy-harnesses.json groups recorded configurations. Historical plan
  rows are not observations and must be kept separate.

## Keys and units

* run_id + attempt + trial_id identifies a comparison cell. The historical
  cell ID is retained as cell_id. The trace ID is the first 24 hexadecimal
  digits of SHA256(canonical JSON [plan_sha256, cell_id]); the join was checked
  against model, case, placement, architecture and repetition for every pair.
  trace_file and trace_line refer to the uncompressed one-based line number.
* harness_id is a content hash over revision, case and configuration. It is
  independent of outcomes. published_fingerprints retain the SDK's own IDs;
  those fingerprints may omit placement and are not globally unique.
* placement is requested catalogue placement. effective_placements and
  layout_by_stage record observed placement, status, message index and tokens.
  A requested placement does not establish that content was admitted.
* status is the original cell terminal status. blocked and indeterminate,
  absent measurements and unsuccessful task outcomes are different states.
* quality_pass and recoverable_quality_pass are original oracle-derived
  outcomes, not human ratings. Legacy receipt schemas use other outcomes.
* *_usd_micros: 1,000,000 units per USD; accounted spend is not necessarily
  invoice cost. *_ms milliseconds, *_us microseconds, *_seconds seconds.
  Tokens may be estimates or provider-reported; distinguish names, and never
  convert empty/unknown cache counters to zero. CSV blanks denote unavailable
  or not applicable fields; JSON preserves explicit nulls.
* traced_stage_count counts stages marked trace_available. A published row
  without an available stage does not constitute a complete observed trace.
  all_attempted_traced means all attempted stages in the published row were
  marked trace_available; it says nothing about unpublished message payloads.
* Legacy source revision and harness revision are the published values, not a
  claim that a later checkout was used. Historical cases, providers, prompts,
  oracle contracts and budget limits can differ between campaigns.

The repository archive retains original published files, including machine
aggregates; the independent-analysis ZIP uses primary per-cell observations,
trajectories and descriptive diagnostics, and filters already-generated
policy comparisons/interpretive summaries. This prevents those assessments
from directing the external analysis. The source index is authoritative for
code version association; no execution was performed to fill missing data.

## Repository archive layout

Extract data/tables.zip and each data/cells-*.zip at the repository root before using the data paths above. The original runs/ tree is byte-preserved from Omnitest. The legacy and sources archives contain the original selected files; this repository archive retains precomputed diagnostics that the neutral analysis ZIP intentionally omits.
