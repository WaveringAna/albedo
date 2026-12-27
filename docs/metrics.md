# Reading Albedo metrics

[Enable the exporter](daemon-lifecycle.md#prometheus-metrics) on the daemon
host. **Prometheus metrics** in terminal settings and WebUI **appearance** is
one shared switch. It takes effect on **daemon restart**. The operator must
provide the port and a separate bearer each time. This is a local service, not
an endpoint on the WebUI or daemon API port.

## Start with the scrape

In Prometheus, find the `albedo` job under **Targets**. Substitute your job name
if you changed it. `up{job="albedo"}` is **1** when Prometheus scraped the
exporter and **0** when it tried and failed. No series? Check the target and job
name. An HTTP 401 means check the separate metrics credential. For 403 check the
loopback Host and remove Origin. A 503 can mean simultaneous collection, timeout
or overflow. Do not retry in a tight loop.

Once the target is up, this lists the metric names with the number of time
series for each. The scrape also includes `# HELP` descriptions and `# TYPE`.

```promql
count by (__name__) ({job="albedo", __name__=~"albedo_.+"})
```

Counters ending in `_total` reset at daemon startup. Use `rate` for events per
second or `increase` for an estimate over a window. A gauge such as
`albedo_quota_accounts` is a current sample, not a count of events. A histogram
has `_count` observations, `_sum` seconds of work and `_bucket` counts for
percentiles. Check `_count` before trusting a percentile. Use a longer window
for sparse traffic. Each `(job, instance)` must identify one daemon. If several
hosts forward local `127.0.0.1:9384` scrapes to a central server, give each
daemon a unique instance label or keep the host label in every grouping.

For a first check, query `albedo_turn_duration_seconds_count`. Zero is normal
before a turn finishes. Wait for a baseline scrape, complete an ordinary turn,
then wait another scrape. Check recent observations with:

```promql
increase(albedo_turn_duration_seconds_count[5m])
```

Fewer than two scrapes can leave this blank. Zero completions leave p95
undefined. One observation does not support a reliable percentile. Histograms
produce `_bucket`, `_sum` and `_count` series for one family.

## What got slower?

| Question                        | Start with                                                                              | What else to check                                                                                                                      |
| ------------------------------- | --------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- |
| Did whole turns slow down?      | `turn_duration`                                                                         | `turn_open` precedes it. `turn_settlement` is inside it. Inbox wait is separate.                                                        |
| Are we waiting on the provider? | `session_model_first_head`, `session_model_first_text`, `session_model_attempt`         | A tool-only reply has no first text. Check retries and backoff.                                                                         |
| Is context work expensive?      | `history_load`, `history_projection`, `model_preparation`, `compaction`                 | `model_input_sizing` is not actual token usage.                                                                                         |
| Are tools or kernels waiting?   | `tool_wait`, `python_cell_reply`, `kernel_cell_terminal`, `kernel_probe_roundtrip`      | A background reply ends the first wait, not the execution.                                                                              |
| Is the daemon overloaded?       | `runtime_admission_wait`, `runtime_worker_service`, `runtime_stalls_total`              | Check `runtime_full_total` for full lanes and `runtime_reservations_total` for successful claims.                                       |
| Is storage blocking work?       | `store_writer_wait`, `store_writer_callback`, `store_batch_commit`, `store_reader_wait` | Look at `store_batches_total` for fallback and `store_checkpoints_total` for incomplete backfills.                                      |
| Did delivery stall?             | `schedule_tick_lateness`, `inbox_consumed_total`, `event_socket_send`                   | Also check `forwarding_events_total`, `subscriber_events_total` and `http_responses_total`. A successful send is not a browser receipt. |

Table entries omit `albedo_`. For timings, append `_duration_seconds` (or just
`_seconds` after `turn_duration`). Here is p95 for completed turn lifetimes in
seconds. Replace the bucket name to compare another timing. These measurements
overlap and have different populations. **Do not add or subtract percentiles.**

```promql
histogram_quantile(0.95, sum by (job, instance, le) (rate(albedo_turn_duration_seconds_bucket[5m])))
```

The p95 is interpolated. It cannot exceed the largest finite bucket (1,800 s for
turns, 600 s for model attempts), even during longer stalls. Check the mean and
the fraction beyond a threshold as well. Durations appear at completion, not as
they accrue. A long turn can register several seconds per second after it ends.
Check `albedo_session_model_attempts_in_flight` for active attempts and
`albedo_metrics_dropped_attempts_total` for capacity loss. A rise in
`albedo_metrics_reclaimed_attempts_total` means the collector found abandoned
slots after owner death. This is not a provider error count. A first head can be
a refusal. First text can include account retries and does not measure screen
paint. The `api_protocol` label (`responses` or `chat_completions`) describes
API compatibility, not the provider or the transport used on the wire.

For a slow write, check `albedo_store_writer_alive` first. If it is 1 and
`albedo_store_writer_active` is 1, watch
`albedo_store_writer_active_age_seconds`. A rising age across scrapes can point
to a long batch. Zero age alone proves neither idleness nor progress. The clock
includes commit and delivery. A queued write contributes no wait time until
dispatch. The gauges track the main ledger, the timings all observed stores.

For admission, compare `albedo_runtime_public_occupied` with
`albedo_runtime_public_waiting`. This example accepts a sample less than five
seconds old **when scraped**:

```promql
albedo_runtime_public_oldest_wait_seconds
and (albedo_metrics_collection_timestamp_seconds - albedo_runtime_public_sample_timestamp_seconds < 5)
and (albedo_runtime_public_sample_timestamp_seconds <= albedo_metrics_collection_timestamp_seconds)
```

This is the age since reservation of the oldest queued or forwarded public slot
at the sample. It excludes owned cleanup and may miss short bursts. A positive
waiting count can have zero age for the first second. Occupied slots include
retained and cancelling work. Check `up` and collection age separately: a sample
fresh at collection may no longer be current. A future sample is suspect. Free
lanes also don't rule out `albedo_runtime_admission_events_total` refusals:
`oversize` means a size rejection and `cleanup_full` means no cleanup credit.

For delivery, check `albedo_schedule_events_total{event="tick_skipped"}` even
when wakeups are punctual. `albedo_inbox_consumed_total` only covers consumed
rows, including holds. For pending work look at
`albedo_inbox_dispatch_candidates` and
`albedo_inbox_dispatch_oldest_age_seconds` alongside
`albedo_inbox_dispatch_timestamp_seconds`. Zero timestamp means unavailable. The
last recipient scan can be old. It counts waiting `steer`, `wait` and `alone`
rows after import and closure filters, including holds. Both inbox ages use the
row's stored creation time, which can predate a session import. Neither measures
time since eligibility or reliably dates a remote send. Check
`albedo_inbox_dispatch_scans_total` for errors. This is not a live count of
runnable inputs. An acknowledgement can be a no-op, not proof of receipt. Never
infer backlog by subtracting these counts or resend on this evidence alone.
Check the original operation and the destination history first. Check socket
refusals alongside send latency. An oversized payload never enters the send
timing. For browser-only diagnostics, see
[live text timing](../robot-docs/web.md#local-live-text-timing). It measures a
local frame opportunity, not physical paint.

## What failed?

For the fraction of observed worker results that failed, include cancellations
in the denominator but not opening or finish writes. For compaction, divide
`albedo_compaction_outcomes_total{outcome="failed"}` by all compaction outcomes
(`changed`, `unchanged`, `failed`) over the same window. Do not count commits or
substitute `error` for `failed`. An automatic fold can fail while the turn
continues with the saved history. A deferred retry is not another failure.

```promql
sum by (job, instance) (rate(albedo_turn_outcomes_total{outcome="error"}[15m]))
/
sum by (job, instance) (rate(albedo_turn_outcomes_total[15m]))
```

One turn can make several model calls. Each call may encounter several accounts.
Compare `albedo_session_model_attempt_errors_total` with
`albedo_sdk_rotation_events_total` and `albedo_model_retry_decisions_total`. An
SDK refusal can be recovered without a failed attempt. A retry decision can be
interrupted before `albedo_session_model_retries_total` increments. Check
`albedo_model_retry_interruptions_total` alongside backoff. An SDK wait can
happen inside a call without model backoff. `rate_limit` includes exhausted
credit and does not count HTTP 429 responses.

```promql
sum by (job, instance, outcome) (increase(albedo_tool_outcomes_total[15m]))
```

A successful tool call can still contain a caught Python error. Compare initial
`albedo_python_tool_results_total`, final `albedo_cell_settlements_total` and
`albedo_python_execution_total`. Look for missing observations in
`albedo_python_observations_total`. The following counts a particular local
selection error: neither model nor prompts supplied to `spawn`. It does not
count missing required Python arguments that fail before validation. Local
checks arrive at settlement, which can be later than a coordinator response. Do
not subtract the two. Coordinator responses are separate in
`albedo_agent_creation_total`. A nonzero job exit can be intentional.

```promql
increase(albedo_agent_selections_total{kind="child",outcome="missing_selection"}[1h])
```

`albedo_binding_errors_total` counts selected argument rejections, even when
caught. `albedo_binding_error_repeats_total` counts repetitions of those same
reasons inside one execution, not across turns. Repeats are a subset, not
additional errors. Check `albedo_binding_error_reports_total{report="missing"}`
for executions with an aggregate but no usable validation counts. Missing
primary reports appear separately in `albedo_python_observations_total`. Nested
reruns normally share one execution but have their own journal writes. Don't
reconcile settlement, driver and execution totals.

A background handoff is not a terminal result. Look for reported errors among
cells the driver tracked after backgrounding, including synthetic handoffs:

```promql
increase(albedo_kernel_cell_terminals_total{path=~"late|finish",outcome="error"}[1h])
```

Lost tracking can leave a handoff without a terminal sample. For saved reruns,
what fraction of reported results from an errored source ran successfully?

```promql
sum without (outcome) (rate(albedo_cell_rerun_outcomes_total{source="error",outcome="success"}[1h]))
/
sum without (outcome) (rate(albedo_cell_rerun_outcomes_total{source="error"}[1h]))
```

This includes interruptions in the denominator. It excludes unknown sources and
copies with no result. This counts attempts, not distinct failed cells: ten
successful reruns of one source say nothing about nine others never retried.
Running without an error does not prove a correct fix.

Kernel probe and reconnect timings cover replies and recoveries only. Check
`abandoned` events beside their p95s.

## Did a timed-out send lead to another model call?

A timeout is **not proof that nothing was sent**. Check the intended channel. A
message can appear before the helper finishes. Conversely, an empty history can
race a send still waiting to retry after a rate limit. Recheck later rather than
resending on that basis. A history match does not uniquely identify the request
that created it.

1. Check `albedo_delivery_writes_total{action="discord",outcome="timeout"}`.
   This is a helper deadline on `discord.send` or `discord.dm`, not a Python
   cell timeout. `after_reply_error` means the helper answered successfully but
   the host operation failed. Even an ordinary error can follow a partial send.
   For `action="agents"`, check `unknown` (coordinator crashed before a known
   commit) and `after_commit_error` (the session was created). Check existing
   agents before creating another one.
2. Compare `albedo_delivery_late_replies_total` and
   `albedo_delivery_late_evictions_total`. A late success is the helper's
   answer, not independent evidence of delivery. These events can fall in a
   different window from the timeout. A missing reply proves nothing.
3. Check what followed. Within five minutes, the first **selected** call to
   start in that session counts, even if it fails. For Discord, `read` is
   history. For `agents.spawn` or `agents.start`, it is `get`, `children` or
   `sessions`. `write` is another send or creation in the same group. `other`
   switches groups. Unlisted calls do not consume this observation.

This fraction asks: among observed follow-ups, how often was the next selected
call a read with `model="yes"`? This means at least one intervening attempt to
record a `kind="turn"` request in the ledger. Retries and failed writes count.
No other request kinds contribute to this label or the check counters below. The
request need not start a new user turn.

```promql
sum without (next, model) (rate(albedo_delivery_followups_total{next="read",model="yes"}[1h]))
/
sum without (next, model) (rate(albedo_delivery_followups_total[1h]))
```

This is not a fraction of all timeouts. Some have no follow-up. Check
`albedo_delivery_followup_losses_total` for expired or displaced observations
and contention. Expiry is counted on access.

For those reads, compare the token totals with reporting coverage:

```promql
increase(albedo_delivery_check_tokens_total[1h])
```

```promql
increase(albedo_delivery_check_requests_total[1h])
```

Only `present` contributes tokens. `unknown` and `write_failed` leave a gap.
These tokens are already part of reported usage. Do not add them again. The
check counters advance when the read starts. The usage counters advance when the
request is recorded, possibly in an earlier window. Do not divide the two
increases to estimate a share of same-window usage. Intervening requests can be
unrelated. This excludes work **after** the read, such as interpreting its
result. It cannot tell you the incremental cost of checking.

For one incident, **ask the agent in the original session** to inspect
`await cells.trace(cell_id)` for each finished cell. Metrics must have been on
during the call. These timings are not in Prometheus or the public trace. The
daemon makes these in-memory details available for up to ten minutes after the
driver receives the trace. Restart clears them, and collisions in the 256 slots
can evict them earlier. The kernel can omit timings near the frame size limit. A
background trace can arrive late or be lost. Retry the lookup, not the
operation.

Match `delivery[].serial` to the next call's `previous_serial` and look for the
same serial in `delivery_late`. A linked read can target a different channel.
For evidence of a rate limit on the send, check `work.rate_limits` and
`work.backoff_us` on its late reply, not the history call. The
[timings](../robot-docs/metrics.md#ambiguous-writes-and-follow-up-reads)
overlap: `kernel_us` covers the host wait and `wait_us` includes the helper
wait. **Do not add them.** The late duration starts at the helper call, not the
timeout. Neither the serial nor any message text appears in Prometheus.

## Are we hitting a limit?

Check `albedo_quota_discovery_state` first: 0 means no observation yet, 1
disabled, 2 returned, 3 partial and 4 crashed. Even a returned list can omit
accounts. Compare `albedo_quota_discovery_timestamp_seconds` with your poll
settings. Zero means no current discovery. A crash can leave an old timestamp.
`albedo_quota_accounts` groups listed accounts by their highest reported
percentage used. `near_limit` starts at 80%, `exhausted` at 100%. **Unknown and
stale are not spare capacity.** A saturated window does not imply every model or
account is blocked. Look at `albedo_quota_polls_total` for failed polls. For
account names, specific limits and reset times, use Albedo's **usage and
limits** view, not Prometheus.

Read the following alongside `sum without (band) (albedo_quota_accounts)` and
the discovery state. Four zero bands can mean no listed accounts. Partial and
crashed discoveries are degraded even if a previous list is visible. New
discovery does not refresh every account reading. Check poll volume over more
than the ordinary interval (10 minutes by default). A reset soon can refer to
**any** window, not the exhausted one. Check the limiting window before waiting.

```promql
albedo_quota_accounts{band=~"near_limit|exhausted|unknown|stale"}
and ignoring(band) (albedo_quota_discovery_timestamp_seconds > 0)
```

## How much input is cached?

Requests are counted when their ledger writes return successfully. That includes
retries and failed calls that report tokens. `kind="turn"` is model work for
turns, not just the final answer. Other kinds include summaries, titles,
background and side calls. An external agent can also report usage. This is not
a bill. For actual charges use provider billing. For input tokens per second,
use the following. If `albedo_request_usage_total{report="present"}` has no
increase, zero reported tokens can mean unknown usage. Partial reporting can
understate totals. Substitute `output` for `input` for output throughput.
Reasoning may overlap output, and cached reads and writes are already part of
input.

```promql
sum by (job, instance, kind) (rate(albedo_request_input_tokens_total[5m]))
```

**Request hit fraction**: among requests reporting cached input, how many read
at least one token from cache?

```promql
sum by (job, instance, kind) (rate(albedo_request_cache_total{result="hit"}[15m]))
/
sum by (job, instance, kind) (rate(albedo_request_cache_total{result=~"hit|miss"}[15m]))
```

**Token hit fraction**: of input tokens on that same reporting set, how many
were cached? One large uncached request can lower this ratio even when many
small requests hit.

```promql
rate(albedo_request_cache_read_tokens_total[15m])
/
rate(albedo_request_cache_read_eligible_tokens_total[15m])
```

**Cache reporting coverage**: check this alongside both fractions. One fully
cached request and 99 equally sized requests without cache data can show 100% on
both fractions but just 1% coverage of reported input.

```promql
rate(albedo_request_cache_read_eligible_tokens_total[15m])
/
rate(albedo_request_input_tokens_total[15m])
```

**Request reporting coverage**: one cached request and 99 requests missing usage
altogether can show 100% on all three ratios above. This fourth ratio counts
requests with a valid cache reading over recorded requests, including missing
and invalid usage in the denominator. Failed ledger writes are separate. Missing
usage has unknown size. Even high request coverage cannot establish what
fraction of **all** input was cached.

```promql
sum without (result) (rate(albedo_request_cache_total{result=~"hit|miss"}[15m]))
/
sum without (report) (rate(albedo_request_usage_total[15m]))
```

A zero denominator means no evidence, not a 0% hit rate. Check missing usage in
`albedo_request_usage_total`, `unreported` and `invalid` cache results in
`albedo_request_cache_total`, and `albedo_request_record_failures_total`.
`albedo_history_events_total{event="cached"}` refers to local history, not the
provider cache.

For external agents using ACP, usage coverage requires both input and output
counts. With valid usage, an omitted cache read count is `unreported` and an
explicit zero is a miss. Omitted cache write and reasoning counts do not
contribute to `albedo_request_optional_reports_total`, even where the ledger
stores zeros.

See the [measurement reference](../robot-docs/metrics.md) for precise start and
stop points, labels, loss conditions and privacy limits.
