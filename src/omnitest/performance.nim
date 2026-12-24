## Project-independent performance projection. Only numeric, persisted attempt
## timings are exported. No sampling of command lines, environment, logs or
## arbitrary adapter artifacts. Missing historical measurements stay null.
import std/[json, algorithm]
import ./common

const PerformanceFields* = ["duration_ms", "capacity_wait_ms", "execution_wall_ms",
  "cpu_user_ms", "cpu_system_ms", "peak_rss_bytes", "fs_input_blocks", "fs_output_blocks"]

proc performanceSummary*(run: JsonNode): JsonNode =
  var samples: array[PerformanceFields.len, seq[int64]]
  var totalAttempts, activeAttempts, completedAttempts = 0
  let units = if run.hasKey("units"): run["units"] else: newJArray()
  if units.kind == JArray:
    for unit in units:
      if unit.kind != JObject or not unit.hasKey("attempts") or unit["attempts"].kind != JArray: continue
      for attempt in unit["attempts"]:
        if attempt.kind != JObject: continue
        inc totalAttempts
        let status = common.getStr(attempt, "status")
        if status in ["running", "dispatching"]: inc activeAttempts
        elif status in ["passed", "failed", "blocked", "timeout", "crashed", "interrupted"]:
          inc completedAttempts
        for i, field in PerformanceFields:
          if attempt.hasKey(field) and attempt[field].kind == JInt and attempt[field].getBiggestInt >= 0:
            samples[i].add int64(attempt[field].getBiggestInt)
  result = %*{"schema": "omnitest.performance/1", "scope": "persisted_command_attempts",
    "attempts": totalAttempts, "active_attempts": activeAttempts,
    "completed_attempts": completedAttempts, "measurements": {}}
  if run.hasKey("native"):
    result["scope"] = %"native_adapter_internal_timing_not_observed"
  for i, field in PerformanceFields:
    samples[i].sort()
    let vals = samples[i]
    var entry = %*{"samples": vals.len, "total": nil, "p50": nil, "p90": nil, "max": nil}
    if vals.len > 0:
      var total: int64 = 0
      var overflow = false
      for value in vals:
        if value > high(int64) - total:
          overflow = true
          break
        total += value
      # A maximum RSS is not additive; overlapping CPU/wall totals are not
      # elapsed campaign duration. Per-attempt distributions remain useful.
      if not overflow and field != "peak_rss_bytes": entry["total"] = %total
      entry["p50"] = %vals[(vals.len - 1) div 2]
      entry["p90"] = %vals[vals.len - 1 - vals.len div 10]
      entry["max"] = %vals[^1]
    result["measurements"][field] = entry
