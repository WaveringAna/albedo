# Prometheus metrics

For common questions and queries, start with the
[operator guide](../docs/metrics.md).

[Enable the loopback listener](../docs/daemon-lifecycle.md#prometheus-metrics)
with a separate read-only bearer. The
[registry](../apps/albedo/src/albedo/telemetry/metrics.gleam) resets at daemon
startup without replaying history. Observations begin when the listener installs
the registry. Early startup work may be absent. Hard stops can leave starts
without outcomes. `up` monitors the scrape, not agent readiness.

Keep shared counters and timers in the tier 0
[telemetry subsystem](gleam-lint.md#core-subsystem-layering-rule). Classify
events in the producer rather than importing higher layers into telemetry. The
[catalog](../apps/albedo/src/albedo/telemetry/metric.gleam) fixes the phase
names, labels and bucket bounds. Producers update atomics directly. Scrapes
query neither storage nor session actors. No prompt, error detail, tool name,
provider URL, model, account, session or workspace identifier is a label.
[Histograms](../apps/albedo/src/albedo/telemetry/histogram.gleam) use monotonic
durations and report seconds. A scrape reads each bucket once. Other values,
including sums, can change between reads.

- `albedo_metrics_start_timestamp_seconds` dates registry initialization.
  `albedo_metrics_collection_timestamp_seconds` dates the live read.
- At 256 occupied [Turn stream](provider-requests.md#turn-stream-metrics) slots,
  a start still counts but increments `albedo_metrics_dropped_attempts_total`
  instead of tracking a live call, result or duration. Independent retry counts
  still apply. `albedo_metrics_reclaimed_attempts_total{api_protocol}` counts a
  dead owner's slot once at reclamation by a scrape or later claim. This is not
  an outcome or proof of a missing result: death can follow a recorded result
  before slot release. Scrape locks do not count.
- One collection at a time has a 250 ms deadline and a 114,688-byte body limit.
  The [listener](../apps/albedo/src/albedo/http/http_metrics.gleam) returns 503
  on contention, failure, timeout or overflow, not stale or partial data. The
  [capacity test](../apps/albedo/test/albedo/observation/metrics_test.gleam)
  budgets at most 136 families and 960 series with room for wide values.

Test new producers through the exported samples. The
[fixture](../apps/albedo/test/albedo/observation/metrics_fixture.gleam) installs
VM-wide state. Register each module using it in the
[runner's timed list](../apps/albedo/test/albedo_test_runner.gleam) so it runs
alone. Cover missing observations and the disabled path as well as success.

## Request ledger and provider cache

The [ledger](../apps/albedo/src/albedo/records/storage/requests.gleam) observes
the result of `record_with_observation` outside the retryable writer callback.
The
[model loop](../apps/albedo/src/albedo/agent/model_loop/loop/provider_attempt.gleam)
calls it through `record`. ACP supplies the observation separately from the
values it stores. A nested call inside another transaction does not prove that
the outer transaction committed. A lost caller can miss a committed write.
`albedo_request_record_failures_total` counts error returns, not definitive
rollbacks. No stream deltas or sizing estimates are added.

[Request totals](../apps/albedo/src/albedo/telemetry/request_totals.gleam) use
the fixed `kind` values `turn`, `summarizer`, `background`, `title`, and `side`.
They include retries, failed requests with last metered usage and
[external agent records](provider-requests.md#what-a-row-holds).

An ACP prompt can aggregate several requests. Without a usage object the
[client](../apps/albedo/src/albedo/agent/acp_client/driver.gleam) records no
row. With one, the
[decoder](../apps/albedo/src/albedo/agent/acp_client/wire.gleam) preserves which
counts were present.
[Prompt recording](../apps/albedo/src/albedo/session/routing/session_agent.gleam)
keeps the existing ledger zero defaults but reports missing usage to both
request and follow-up counters if either input or output was absent. Only
supplied cache and thought counts establish optional coverage.

- `albedo_request_usage_total{report}` counts each successful write as
  `present`, `missing` or `invalid` (input or output outside nonnegative signed
  64-bit range). Only `present` contributes to the remaining families.
- `albedo_request_input_tokens_total` includes cache reads and creation.
  `albedo_request_output_tokens_total` may include reasoning. Do not add
  `albedo_request_reasoning_tokens_total` to output.
  `albedo_request_cache_write_tokens_total` counts aggregate creation only,
  never its TTL breakdowns. `albedo_request_optional_reports_total{field}`
  counts valid `reasoning` and `cache_write` fields, including zeros. Negative
  counts and writes exceeding input are excluded.
- `albedo_request_cache_total{result}` uses `hit` for positive cached input,
  `miss` for reported zero, `unreported` for absence and `invalid` for negative
  or larger than input. Only hits and misses contribute cached input to
  `albedo_request_cache_read_tokens_total` and whole input to
  `albedo_request_cache_read_eligible_tokens_total`. See the
  [two cache fractions](../docs/metrics.md#how-much-input-is-cached).

## Account pressure and retry layers

- The [quota actor](../apps/albedo/src/albedo/platform/accounts/quota.gleam)
  counts `albedo_quota_polls_total{outcome}` and times
  `albedo_quota_poll_duration_seconds` from dispatch to handled reply or crash,
  including persistence and healing. `success` describes the source report, not
  a guaranteed write. `report_error`, `driver_error` and `crash` are separate.
  `albedo_quota_polls_reset_soon_total` counts successful reports with any reset
  in the next 15 minutes, once per poll.
- `albedo_quota_discoveries_total{outcome}` counts handled replies (`returned`,
  `partial`) and monitored discovery worker deaths (`crashed`), including late
  replies after disablement. `albedo_quota_discovery_state` records 0 until
  observed, 1 disabled, 2 returned, 3 partial, 4 crashed. `partial` flags a
  provider configuration read error (including a missing file) or routing
  failure for a source or matched profile. Unsupported profiles, missing feeds
  or sources that return an empty list need not mark it partial. The last list's
  timestamp advances on partial replies but not crashes.
- [Quota observations](../apps/albedo/src/albedo/platform/accounts/quota_metrics.gleam)
  publish `albedo_quota_accounts{band}` per listed key by highest nonnegative
  percentage used. `below_80_percent`, `near_limit` (80 to below 100) and
  `exhausted` (100 or higher) are not routing decisions. No reading, no
  percentage or failed poll means `unknown`. A reading becomes `stale` at the
  worst window's reset (latest on ties), twice the chosen cadence since
  dispatch, or a discovery crash. Expiry is checked on existing work, with tick
  sweeps at most once a minute. `albedo_quota_discovery_timestamp_seconds` dates
  the last returned discovery, not each reading. Even an empty or incomplete
  enumeration can return. Zero means disabled or no discovery. No
  [quota history](quota.md) is replayed.
- [SDK rotation](../packages/albedo_sdk/src/albedo_sdk/rotation.gleam) counts
  `albedo_sdk_rotation_events_total{event}` on typed `rate_limited` and
  `credential_rejected` refusals. `immediate_retry` is a dispatch with a
  pool-distinct credential, possibly the same renewed account. `wait` starts a
  pause. Reselection after a pause is not an immediate retry. `stopped` means no
  further SDK retry on this path, not necessarily an empty pool.
- [Turn retry observations](../apps/albedo/src/albedo/agent/model_loop/retry_metrics.gleam)
  split tracked non-cancelled errors in
  `albedo_session_model_attempt_errors_total` by `api_protocol` and `reason`
  after the restart gate. `network` includes unexpected end, `auth` includes
  account blocks other than out of credit, `rate_limit` includes out of credit.
  These are typed causes, not inferred HTTP status codes.
  `albedo_model_retry_decisions_total{reason}` counts entry to backoff after
  notice publication, even without an attempt slot.
  `albedo_model_retry_interruptions_total` counts stop signals during those
  waits. Compare with [actual starts](provider-requests.md#turn-stream-metrics).

## Session turns and model preparation

The [session actor](../apps/albedo/src/albedo/session/turns/session_turn.gleam)
records ordinary turns separately from background work and explicit compaction.
These are overlapping intervals. Never sum them or subtract percentiles to infer
another duration.

- `albedo_turn_open_duration_seconds` runs from submission of the input write
  after worker launch to its callback, including failed writes.
- `albedo_turn_duration_seconds` starts on receipt of a successful opening, not
  inbox admission. It ends just before releasing the run, including settlement
  and any requester answer writes. `albedo_turn_settlement_duration_seconds`
  measures the finish write through its callback. Both writes include queuing
  and delivery to the actor, not just SQL execution.
- `albedo_turn_openings_total{outcome}` counts `opened` or `failed`.
  `albedo_turn_outcomes_total{outcome}` counts the worker result at settlement
  (`success`, `error` or `cancelled`). `albedo_turn_finish_write_failures_total`
  counts independent write failures. A successful answer can have a failed
  finish write. A withdrawn input can cause a failed opening.

The [native model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam)
can prepare many times in one turn. See
[Turn stream metrics](provider-requests.md#turn-stream-metrics) for first head,
first text, full attempt, retries and backoff.

- `albedo_model_preparation_duration_seconds` includes
  [compaction](compaction.md) and sizing, including forced preparations.
  `albedo_model_input_sizing_duration_seconds` measures the strategy's request
  sizing callback, not individual row estimates.
- `albedo_model_input_counts_total{outcome}` distinguishes an absent callback
  (`unavailable`), `success`, returned `error` and a caught exception
  (`raised`). `albedo_model_input_count_duration_seconds` times only a present
  callback. A
  [memoized skip](../packages/albedo_sdk/src/albedo_sdk/token_count.gleam) can
  return an error without a network request. This is not HTTP latency.
- `albedo_model_input_sizes_total{source}` describes the
  [resulting size](../apps/albedo/src/albedo/agent/model_loop/measured.gleam):
  `endpoint` even for a count of zero, `continued` for a nonzero contribution
  from reported usage, otherwise `estimated`.

## History and compaction

- The
  [history loader](../apps/albedo/src/albedo/session/history/session_history.gleam)
  counts `albedo_history_events_total{event}`. `cached` means `ensure_history`
  already had entries, even an empty list. `read` includes whole, partial and
  lazy entry reads. Reusing a prefix and loading a tail still costs a read.
  `albedo_history_load_duration_seconds` times those reads, not metadata or
  settlement. `albedo_history_projection_duration_seconds` times conversion of
  loaded entries for the model. Both include returned failures (`read_failed`
  and `projection_failed`). These are not provider cache hits.
- The
  [preparation owner](../apps/albedo/src/albedo/agent/context/preparation.gleam)
  counts `albedo_compaction_starts_total{trigger}` on a started fold (`manual`,
  `automatic`, `overflow`). `albedo_compaction_outcomes_total{outcome}` counts
  the returned result (`changed`, `unchanged`, `failed`). An automatic fold that
  [falls back to a fresh projection](compaction.md#summary-failures-and-progress)
  still counts as `failed` when marked `fold_failed`. A preparation that defers
  the retry starts no fold and counts no outcome.
  `albedo_compaction_commits_total` records the independent after-commit
  callback. A later projection failure does not undo that commit.
  `albedo_compaction_duration_seconds` runs from the before-fold callback to
  preparation return, including hooks and final projection, not initial sizing.
- In
  [SDK token counting](../packages/albedo_sdk/src/albedo_sdk/token_count.gleam),
  `albedo_sdk_count_requests_total{outcome}` distinguishes memoized `skipped`
  decisions from `answered` (including zero), `refused`, `transport_error` and
  `invalid` results. `albedo_sdk_count_exchange_duration_seconds` times the HTTP
  helper through decoding and cleanup, not earlier encoding, credential
  resolution, memo skips or other providers' implementations. For actual
  [token usage](provider-requests.md#usage-totals) and
  [account limits](quota.md), use the separate usage records. A count request is
  not consumption.

## Tools and cells

The [tool step](../apps/albedo/src/albedo/agent/model_loop/tool_step.gleam)
counts `albedo_tool_starts_total` after the running projection is accepted. A
prior cancellation is not a start. `albedo_tool_wait_duration_seconds` includes
hooks, acquisition and invocation but excludes result commit. The
[runtime](../apps/albedo/src/albedo/runtime/request/tools.gleam) counts binding
calls rewritten as Python in `albedo_tool_rewrites_total`.

`albedo_tool_outcomes_total{outcome}` distinguishes `blocked` by a hook,
`unavailable` at acquisition, `unknown` tool, extension `refused`, tool output
`success` or `error`, and `aborted` before producing output. A post-call halt
does not change the result. `albedo_tool_commit_failures_total` separately
counts commits that failed or did not confirm exactly one row. Missing
confirmation does not prove rollback. These are outer calls, not individual
Python bindings, jobs or task outcomes. Compare with
[historical activity counts](stats.md).

- `albedo_python_tool_results_total{outcome}` counts the
  [Python tool](../apps/albedo/src/albedo/kernel/commands/python_tool.gleam)'s
  initial result before journal settlement: `invalid`, `busy`, `lost`,
  `detached`, `unavailable`, `success`, `backgrounded`, `error` or
  `interrupted`. `albedo_python_cell_reply_duration_seconds` times
  [driver execution](../apps/albedo/src/albedo/kernel.gleam) for dispatched
  model cells through the first reply. It includes the outbox write but excludes
  preflight rejection, decoding, image reads and settlement.
- `albedo_cell_settlements_total{outcome}` counts confirmed terminal
  [journal](../apps/albedo/src/albedo/kernel/journal.gleam) writes (`success`,
  `error`, `interrupted`, or `unavailable` for terminal kernel errors).
  Backgrounding and detachment leave a cell open. Its later completion is one
  settlement, not another tool reply. Runtime cells and reruns count too.
- `albedo_cell_reruns_total{event}` counts saved copies (`saved`) and the subset
  whose source had error status (`after_failure`). `rejected` counts failed
  [host prepare calls](../apps/albedo/src/albedo/kernel/commands/cells.gleam),
  including storage errors. `albedo_cell_rerun_outcomes_total{source,outcome}`
  records committed kernel finish reports for parented cells (`success`, `error`
  or `interrupted`). With metrics enabled, prepare includes a boolean hint about
  the immediate source at copy time. The
  [kernel](../python/runtime/cells/albedo_cell_tools.py) echoes it inside the
  finish outcome, outside saved data. True means `error`, false `other`
  (including unfinished), absent or malformed `unknown`. Not an authenticated
  claim, source comparison or assessment of correctness. Direct upgrade cleanup
  bypasses those reports. Compile-only checks and local Python argument failures
  are not reruns.

## Python execution and agent creation

When enabled, the [daemon](../apps/albedo/src/albedo/kernel.gleam) adds
`cell_metrics_v1: true` to each execute command. The
[kernel](../python/runtime/cells/albedo_cells.py) snapshots a fixed set of
[per-execution counters](../python/runtime/wire/albedo_cell_metrics.py) on
completion, before asynchronous cleanup. There is no separate message or change
to the stored outcome. Older
[wire readers](../python/runtime/wire/albedo_protocol.py) ignore unknown fields.
Only literal `true` enables the aggregate.

- `albedo_python_observations_total{event}` counts the first confirmed terminal
  [report](../apps/albedo/src/albedo/kernel/cell_metrics.gleam) at journal
  settlement, including late completions and claims. `covered` means a valid
  aggregate. `missing` includes older kernels, malformed or absent aggregates,
  and synthetic reports. A parented rerun without its own valid aggregate counts
  as `nested` instead. It shares the enclosing execution's counters. Direct
  journal cleanup and kernel-level errors are not reports. Each selection or
  validation counter stops at 65,535 per execution. Another increment marks that
  covered report `saturated`.
- `albedo_python_execution_total{stage}` counts `ok`, `compile_error`,
  `runtime_error`, `interrupted`, `deadline` or `memory` for covered reports. A
  `SyntaxError` raised by running code is a runtime failure.
- `albedo_binding_error_reports_total{report}` counts `present` or `missing`
  sibling `binding_errors_v1` objects per covered execution. The five bounded
  counters must all decode, with no extra keys. An old or malformed sibling does
  not invalidate the main report. `albedo_binding_errors_total{reason}` counts
  explicit [local checks](../python/runtime/cells/albedo_cell_tools.py):
  `parallel_argument` for non-awaitables passed directly or in an iterable,
  `display_content` for non-string content, `output_limit` for `output.read`
  above the preview cap, `run_timeout` for numeric
  [run](../python/bindings/execution/albedo_plugins/run.py) timeout range
  rejections (including piped calls, not elapsed deadlines or `wait_for`).
  `albedo_binding_error_repeats_total` counts each such rejection after the
  first of its reason in the same execution. Counts include caught exceptions
  and nested reruns, not arbitrary Python errors or subsequent cells.
- `albedo_agent_selections_total{kind,outcome}` counts child spawn and peer
  start local
  [selection checks](../python/bindings/session/albedo_plugins/agents.py),
  including repeated, concurrent and caught errors. A nested rerun contributes
  checks to its enclosing execution. `missing_selection` means neither model nor
  prompts. `invalid` counts other type or value rejections here. `accepted`
  precedes later checks and does not guarantee creation. Earlier failures such
  as missing required Python arguments never reach this validator.
- `albedo_agent_creation_total{kind,outcome}` and
  `albedo_agent_creation_duration_seconds` measure child and peer requests to
  the
  [coordinator](../apps/albedo/src/albedo/runtime/services/session_control.gleam),
  including unavailable handlers, model choice, plan and initial post. Errors
  can follow a commit. Success does not establish task delivery or completion.
- The [driver](../apps/albedo/src/albedo/kernel/driver.gleam) counts
  `albedo_kernel_job_releases_total{outcome}` when a cleanup confirmation
  removes a tracked process group. `timeout` takes priority over `zero` and
  `nonzero`. Missing status can produce `unknown`. A repeated confirmation does
  not count again. `albedo_kernel_job_cleanup_failures_total` counts per-job
  failure reports, potentially several before release. This is not a census of
  all jobs.

## Ambiguous writes and follow-up reads

The [kernel host route](../apps/albedo/src/albedo/telemetry/delivery.gleam)
observes eight methods only when the registry is installed. Observation does not
inspect arguments, change a deadline, retry a write or fetch history. The
[RPC envelope](../packages/albedo_sdk/src/albedo_sdk/rpc.gleam) adds
`delivery_v1` beside the result, never inside it. Host events can outlive a
cancelled kernel waiter. They do not prove the agent saw the answer.

- `albedo_delivery_writes_total{action,outcome}` records one returned host
  result per `discord.send` or `discord.dm` (`discord`), `agents.spawn` or
  `agents.start` (`agents`). Both have `success` and `error`. An error is not
  proof of no effect. Discord `timeout` is a helper wait deadline, not manager
  lookup or HTTP failure. `after_reply_error` means the helper succeeded but the
  route failed, for example during
  [bookkeeping](../extensions/discord/src/albedo_ext_discord/messages/outbound.gleam).
  Agents `unknown` is a
  [coordinator crash](../apps/albedo/src/albedo/runtime/services/session_control.gleam)
  without an observed commit. `after_commit_error` follows a successful
  [creation commit](../apps/albedo/src/albedo/session/registry.gleam), for
  example when posting the first letter fails. Coordinator counters also cover
  non-kernel calls. Do not add these populations.
- `albedo_delivery_late_replies_total{outcome}` counts `success` or `error` from
  a matching helper reply to a timed-out Discord write. The
  [reader](../packages/albedo_sdk/src/albedo_sdk/helper_port.gleam) retains up
  to 64 cancelled waits per helper, without reply addresses or payloads.
  Capacity eviction or reader cleanup without a reply increments
  `albedo_delivery_late_evictions_total` for writes. Abrupt death can lose
  observations. The
  [timeout race](../packages/albedo_sdk/src/albedo_sdk/helper_trace.gleam)
  counts the match even if the reader published before the waiter timed out.
  Neither the error nor a late reply changes the original result.
- `albedo_delivery_followups_total{action,next,model}` consumes one marker at
  the first selected call start in the same session less than five minutes after
  `discord` timeout or `agents` unknown or after-commit error. `action`
  identifies the trigger. `read` means `discord.history` for Discord, or
  `agents.get`, `agents.children` or `agents.sessions` for agents. `write` means
  either write in the same group. `other` crosses groups. Even a refused call
  counts. Background activity can consume a marker. No target, message, intent
  or successful verification is inferred.
- `albedo_delivery_followup_losses_total{reason}` reports
  [marker](../apps/albedo/src/albedo/telemetry/followup.gleam) replacement or
  IDs over 256 bytes (`displaced`), expiry on access (`expired`) or failed
  updates (`contended`, including stale tables). The 1,024 hashed slots compare
  exact session IDs and retry at most eight times in total. Concurrent updates
  follow successful table operations. No sweep runs. Silence is not a negative
  result. Restart clears pending markers.
- `model="yes"` means at least one intervening Turn
  [ledger write attempt](../apps/albedo/src/albedo/records/storage/requests.gleam),
  including retries and failed writes, not another user turn. At a `read` only,
  `albedo_delivery_check_requests_total{action,report}` adds attempts with valid
  input and output (`present`), missing or invalid usage (`unknown`) or failed
  persistence (`write_failed`). Only present reports contribute to
  `albedo_delivery_check_tokens_total{action,direction}` (`input`, `output`).
  These sums saturate per marker at signed 64-bit max. The check counters
  advance at read start, not at each ledger write. They overlap ledger totals,
  exclude later interpretation and do not measure incremental cost. See the
  [operator queries](../docs/metrics.md#did-a-timed-out-send-lead-to-another-model-call).

### One call in a finished cell

With execution metrics enabled, the
[kernel](../python/runtime/cells/albedo_cells.py) sends up to 16 selected
completed RPCs in reply order. The compact `delivery_json_v1` string sits beside
`trace`, never inside it. It is omitted over 8 KiB or near the
[frame limit](../python/runtime/process/albedo_link.py). Even an older daemon
that saves the trace verbatim cannot publish that sibling. Do not store private
diagnostics in the [v1 journal](../apps/albedo/src/albedo/kernel/journal.gleam)
or fork snapshots.

Use `await cells.trace(id)` in the original session. Only after
[authorizing the saved trace](../apps/albedo/src/albedo/kernel/commands/cells.gleam)
can the [registry](../apps/albedo/src/albedo/telemetry/delivery_receipts.gleam)
attach `delivery` and, on overflow, `delivery_truncated`. The
[driver](../apps/albedo/src/albedo/kernel/driver.gleam) supplies the session.
Both session and cell ID must match. Reports are readable for ten minutes from
observation, subject to replacement in 256 slots. Expiry is checked on read, not
an erasure timer. Restart clears them. They do not transfer with the session.
Older kernels, cancelled waits or failed settlement can leave gaps. For
background cells the
[event drain](../apps/albedo/src/albedo/kernel/commands/python_tool.gleam) can
lag completion. A later trace lookup may succeed, but buffering is bounded and a
missing trace does not justify replaying a write.

`serial` is a random local join hint, not an external ID or authentication.
`previous_serial` links a consumed marker. `ok` describes the host result.
`phase` is `no_helper`, `answered`, `refused`, `timeout`, `unavailable`,
`unknown` or `after_commit_error`. The microsecond durations are nested:

- `kernel_us` runs from just before sending the host call to receiving the
  reply. `host_us` covers host dispatch including route work after the helper.
- `before_us` covers route work before the first helper call. `wait_us` includes
  submission and waiting for the helper. Optional
  [Discord work](../python/runtime/services/albedo_discord.py) gives command
  `elapsed_us`, REST attempts (`requests`), observed `rate_limits` and actual
  `backoff_us`. Lookups, multipart posts and retries can add REST attempts.
- On a fresh trace read, `delivery_late` may match a timed-out write's serial
  with `outcome`, `elapsed_us` and optional `work`. The elapsed time starts **at
  helper call start**, not at timeout, and may be shorter than the caller wait
  in a scheduling race. `evicted` is loss, not an answer. This
  [read-time overlay](../apps/albedo/src/albedo/telemetry/delivery_receipts.gleam)
  does not rewrite the journal. It requires the same enabled daemon, an exact
  session and serial match and a receipt under ten minutes old. Only 256 slots
  exist. A collision replaces an older entry.

## Kernel probes

The [driver](../apps/albedo/src/albedo/kernel/driver/owner.gleam) measures
dispatch to matching pong on one connection in
`albedo_kernel_probe_roundtrip_duration_seconds`. This includes scheduling and
link delays. It does not time cell execution.
`albedo_kernel_probe_events_total{event}` counts `started`, `answered` and
`abandoned` probes. `unanswered_tick` counts
[liveness misses](kernel.md#unresponsive-kernels), possibly several for one
ping. `disconnected` counts runtime bridge loss even without a probe. No
activity on an unwatched kernel is not evidence of health.

[Recovery](../apps/albedo/src/albedo/kernel/driver/recovery_metrics.gleam)
counts `albedo_kernel_reconnect_events_total` from the first retryable runtime
loss. Repeated losses do not restart the clock. Compatible hello after replay
ends `albedo_kernel_reconnect_duration_seconds`. A protocol mismatch or normal
driver halt abandons the outage without a sample. Startup, confirmed death
without a retry and driver crashes can have no observation.

`albedo_kernel_cell_terminal_duration_seconds` runs from tracked dispatch to a
terminal frame or background finish receipt.
[Driver](../apps/albedo/src/albedo/kernel/driver.gleam)
`albedo_kernel_cell_terminals_total{path,outcome}` distinguishes terminal `done`
on a started cell (`direct`) from `done` after driver backgrounding (`late`) and
durable `cells.finish` (`finish`). The latter requires a matching terminal frame
and successful host reply but stops timing at receipt. `success`, `error` and
`interrupted` are reported statuses, not journal results. Backgrounding can be
synthesized. Lost tracking, a live-count reset or failed finish can leave no
terminal observation. Claims without a live start, duplicate reports and
synthetic endings are not additional samples. The initial caller's wait starts
earlier and can end before this interval.

## Runtime pressure

- The [admission owner](../apps/albedo/src/albedo/runtime/admission/owner.gleam)
  samples existing metadata before forwarding at most once per second.
  `albedo_runtime_public_occupied` includes all public slots, even cancelling
  and retained ones. `albedo_runtime_public_waiting` includes only queued and
  forwarded public slots. `albedo_runtime_public_oldest_wait_seconds` is the
  oldest such reservation's age in whole seconds at sampling, zero also when
  empty. Owned cleanup is excluded.
  `albedo_runtime_public_sample_timestamp_seconds` is zero before sampling or at
  orderly shutdown. Reject stale timestamps after a stall or kill. Short bursts
  can fall between samples.

- `albedo_runtime_admission_events_total{event}` counts
  [reservation](../apps/albedo/src/albedo/runtime/admission.gleam) refusals
  (`oversize` including recovery, `cleanup_full` for generation credits),
  `cancelled` transitions and actual slot releases (`released`).
  `albedo_runtime_full_total{lane}` counts public slots refused because a
  specific lane was full. Release is not delivery.
  `albedo_runtime_admission_wait_duration_seconds` measures reservation through
  the first `Forwarded` to `Running` transition. Not every reservation reaches
  it.
- `albedo_runtime_worker_events_total{event}` counts
  [scheduler](../apps/albedo/src/albedo/runtime/boot.gleam) dispatch
  (`started`), a reported result including errors (`finished`) or worker death
  without a result (`exited`). `albedo_runtime_worker_service_duration_seconds`
  ends when the runtime handles the result or death, before acknowledgment. The
  [measurement owner](../apps/albedo/src/albedo/runtime/boot/measurement.gleam)
  keeps one timestamp per active worker. The
  [JSONL fixture](perf.md#runtime-admission-measurements) is separate. Scraping
  does not enable its queue scans or disk writes.
- The [stall monitor](../apps/albedo/src/albedo/observation/stalls.gleam) counts
  `albedo_runtime_stalls_total{event}` before limiting log output. Long GC, long
  scheduling, large heaps and busy ports count observations.
  `albedo_runtime_stall_log_omissions_total{reason}` counts omitted lines by
  `queue_drop` or `rate_limited`. Only wakes meeting the monitor's late
  threshold count `late_wake` and contribute to
  `albedo_runtime_stall_lateness_duration_seconds` (excess over the due time).
  The delay alone does not establish a host fault.

  A `long_schedule` log line adds the `module:function/arity` where the process
  was scheduled in and out, or `unknown` where the VM reports none. A port's
  line names its operation instead. The stall lies between the two locations, so
  neither one alone identifies the slow call. The time is wall-clock, so it
  includes swapping. Locations carry no arguments and are not metric labels.

- `albedo_runtime_reservations_total{lane}` counts winning public slot claims.
  `albedo_runtime_reservation_reprobes_total` counts the subset needing more
  than one probe, not current occupancy. `albedo_runtime_cleanup_events_total`
  counts required cleanup inserts and coalescing, plus credit transitions. Do
  not sum those independent events to estimate queue size.

## Storage

The host installs a
[typed observer](../packages/albedo_sdk/src/albedo_sdk/observation.gleam)
alongside the registry. Only the daemon can install it under the
[extension rules](extensions.md). Callbacks run inside SDK operations. Keep
those callbacks bounded and nonblocking. Never query the store, send work to
another process or call extensions in them.

The [store](../packages/albedo_sdk/src/albedo_sdk/store.gleam) measures:

- `albedo_store_writer_alive` checks the main ledger writer PID bound at
  [startup](../apps/albedo/src/albedo/lifecycle/server.gleam). Only that process
  updates the [active clock](../apps/albedo/src/albedo/telemetry/metrics.gleam).
  `albedo_store_writer_active` spans first dispatch through grouping, retries,
  callback, commit and delivery, not queued requests or close. Inline reentry
  does not reset it. `albedo_store_writer_active_age_seconds` is monotonic
  elapsed time at collection, zero when inactive or dead. Other SDK stores
  contribute timings, not these gauges.
- `albedo_store_writer_wait_duration_seconds` from submission to dispatch into
  the writer's group, including standalone runs. Inline reentrant writes do not
  queue. Time behind other callbacks in the group is not queue wait.
- `albedo_store_writer_callback_duration_seconds` per returned attempt,
  including errors and retries. `albedo_store_batches_total{outcome}` counts
  grouped commits and fallbacks, not rows. A failed batch can rerun every
  callback without another queue wait.
  `albedo_store_batch_commit_duration_seconds` measures grouped commit attempts,
  not earlier failures.
- `albedo_store_reader_wait_duration_seconds` and
  `albedo_store_capture_wait_duration_seconds` from ordinary or capture pool
  submission to callback entry. They exclude SQL work, callbacks that never
  start and in-memory reads without a pool.

The existing
[passive checkpointer](../packages/albedo_sqlite/src/albedo_sqlite/checkpoint.gleam)
reports `albedo_store_checkpoints_total` and
`albedo_store_checkpoint_duration_seconds` for actual attempts including close.
A query error is `error`. A busy or unusable result is `unknown`. A valid result
is `full` or `partial`. `albedo_store_checkpoint_frames` and
`albedo_store_checkpoint_remaining_frames` describe the current WAL cycle at the
last valid attempt, not how much work that attempt did or current file size.
Check `albedo_store_checkpoint_timestamp_seconds` first. It is zero before a
valid sample and after errors or unknown results. Idle stores may have old
samples. Collection never requests a checkpoint.

## Dispatch and delivery

- `albedo_inbox_dispatch_scans_total{outcome}` counts `returned` and `error`
  from
  [recipient queries](../apps/albedo/src/albedo/records/storage/mail/sql/recipients.sql)
  on restore and dispatch. `albedo_inbox_dispatch_candidates` counts rows, not
  recipients: waiting `steer`, `wait` or `alone` after import and closure
  filters, including holds. `albedo_inbox_dispatch_oldest_age_seconds` uses the
  minimum local creation time at the scan in whole seconds, zero for empty,
  nonpositive, noninteger or future minima.
  `albedo_inbox_dispatch_timestamp_seconds` is zero before success or after
  error. An error leaves the previous values in place. These are not live depth,
  eligibility or time since remote send.

- The [dispatcher](../apps/albedo/src/albedo/session/registry/dispatcher.gleam)
  times tick work through maintenance, schedules and mail on normal return in
  `albedo_schedule_dispatch_duration_seconds`. This is not wake lateness.
  `albedo_schedule_events_total{event}` counts `tick_skipped` when the
  [registry](../apps/albedo/src/albedo/session/registry.gleam) finds a busy
  dispatcher, even a mail-only one, and `query_failed` per failed due query.
  Each returned occurrence has one outcome. `posted` requires a confirmed post.
  `transferred` and `heartbeat_skipped` require a successful standalone advance.
  `advance_failed` is a standalone advance error. `post_failed` includes advance
  errors inside the posting transaction. `stale` means no change. `moved` means
  a refusal was attempted. Lookup and move check errors count separately.
- `albedo_http_responses_total{class}` and
  `albedo_http_response_duration_seconds` measure the returned
  [daemon handler](../apps/albedo/src/albedo/lifecycle/server.gleam) response
  through coding. This includes delegated webhook requests, not early intake
  refusals, the agent listener, metrics scrapes or escaped exceptions. A
  [WebSocket upgrade](../vendor/mist/src/mist.gleam) can return 200 after
  sending 101. Neither the class nor the time proves client delivery.
- `albedo_subscriber_events_total{event}` counts the first invalidation of a
  pending
  [subscriber batch](../apps/albedo/src/albedo/platform/bus/bus_queues.gleam)
  and the first overflow transition per subscription, not publishes, drained
  events or client rendering.

- [Tick lateness](../apps/albedo/src/albedo/session/schedule_metrics.gleam) in
  `albedo_schedule_tick_lateness_duration_seconds` measures time beyond the
  expected wake, including busy skips. Ticks armed before installation are
  excluded. `albedo_schedule_occurrences_total{age}` uses the wall-clock query
  cutoff minus the due time, not monotonic elapsed time. The same row can be
  seen on later retries.
- [Mail](../apps/albedo/src/albedo/records/storage/mail.gleam) counts committed
  `albedo_inbox_events_total` for inserts, consumption by `receive` and explicit
  drops including withdrawals and closed-recipient bounces. This excludes
  operation cancellation, replacement drops, cascades and transfer settlement.
  Never infer net depth. The
  [inbox accounting helper](../apps/albedo/src/albedo/telemetry/inbox_metrics.gleam)
  groups consumed rows by wall age including holds and updates
  `albedo_inbox_consumed_total{age}` after commit. Future or nonpositive
  creation timestamps are unknown. Neither age series measures currently waiting
  work.
- [Forwarding](../apps/albedo/src/albedo/records/transfer/forwarding.gleam)
  counts `albedo_forwarding_events_total` at outbox handoff and acknowledgement
  write success, including no-ops, peer retry, actual bounce transition and
  failed push or collect batches. `albedo_forward_push_duration_seconds` and
  `albedo_forward_collect_duration_seconds` cover relay calls and decoding, not
  preparation, settlement or backoff. Collection includes long polling.
- [Live events](../apps/albedo/src/albedo/http/event_delivery.gleam) count
  `albedo_event_socket_sends_total` and
  `albedo_event_socket_send_duration_seconds` on returned `/events` WebSocket
  sends including control frames. Timing includes framing, not JSON encoding.
  `albedo_event_socket_payload_bytes_total` counts UTF-8 payload on success, not
  network bytes. `albedo_event_socket_refusals_total` separates payload and
  subscription limits before sending. None of these observations cover terminal
  sockets, browser receipt or paint. The
  [live text frame diagnostic](web.md#local-live-text-timing) stays in the
  browser.
