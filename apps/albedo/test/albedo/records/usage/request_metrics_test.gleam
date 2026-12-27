//// A failed stream can cost tokens, but a failed ledger write must not
//// inflate consumption. Only the real transaction and exported series can
//// catch counting before commit or mixing kinds and cache denominators.

import albedo/agent/acp_client/wire
import albedo/observation/metrics_fixture
import albedo/records/history/conversation
import albedo/records/storage/requests
import albedo/records/storage/stream_trace
import albedo/runtime/services/core_store
import albedo/session/routing/session_agent
import albedo/support/store_fixture
import albedo/telemetry/delivery
import albedo/telemetry/followup
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model.{type Usage, Usage}
import albedo_property
import albedo_protect
import albedo_sdk/helper_trace
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/json
import gleam/option.{type Option, None, Some}
import qcheck

fn attempt(kind: requests.Kind, usage: Option(Usage)) -> requests.Call {
  requests.Call(
    session: "s",
    kind:,
    profile: "profile",
    provider: "provider",
    account: None,
    model: "model",
    effort: None,
    started_ms: 1,
    finished_ms: 2,
    outcome: requests.Completed,
    usage:,
    prefix: requests.direct_prefix("", [], []),
    cache_marks: [],
    run_id: "run",
    input_chain: "",
    streamed: stream_trace.Streamed(None, 0, 0, 0),
    reported: stream_trace.unreported,
    max_output_tokens: None,
    output_room: None,
    kept: None,
  )
}

fn partial_hit() -> qcheck.Generator(Usage) {
  use read <- qcheck.bind(qcheck.bounded_int(1, 100_000))
  use short <- qcheck.bind(qcheck.bounded_int(1, 1000))
  use long <- qcheck.bind(qcheck.bounded_int(1, 1000))
  use thoughts <- qcheck.map(qcheck.bounded_int(1, 500))
  Usage(
    input_tokens: read + short + long + 10,
    output_tokens: thoughts + 3,
    cached_input_tokens: Some(read),
    cache_creation_tokens: Some(short + long),
    cache_write_5m_tokens: Some(short),
    cache_write_1h_tokens: Some(long),
    reasoning_tokens: Some(thoughts),
  )
}

fn with_ledger(run: fn(store.Store) -> Nil) -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
  })
  let assert Ok(Nil) = conversation.initialise(ledger)
  let assert Ok(Nil) =
    conversation.create(
      ledger,
      session_info.Info(
        "s",
        "session",
        "/tmp",
        "provider",
        "model",
        albedo_model.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  run(ledger)
}

/// The ACP decoder used to count absent token fields as reported zeros.
pub fn omitted_agent_counts_do_not_establish_coverage_test() -> Nil {
  use ledger <- with_ledger()
  use registry <- metrics_fixture.record()
  let sample = metrics_fixture.sample(registry, _)
  let record = fn(kind, counts) {
    let assert Ok(wire.Stopped(wire.EndTurn, Some(usage))) =
      json.parse(
        "{\"stopReason\":\"end_turn\",\"usage\":" <> counts <> "}",
        wire.stopped(),
      )
    let assert Ok(_) =
      session_agent.record_prompt(ledger, attempt(kind, None), usage)
    Nil
  }
  record(requests.Turn, "{\"inputTokens\":100,\"outputTokens\":2}")
  // The old ledger representation is intentional even for omitted fields.
  let assert Ok(#([row], _)) = requests.page(ledger, "s", 0, 0, 1)
  assert requests.row_usage(row)
    == Some(Usage(100, 2, Some(0), Some(0), None, None, Some(0)))
  assert sample(
      "albedo_request_cache_total{kind=\"turn\",result=\"unreported\"}",
    )
    == 1
  assert sample(
      "albedo_request_cache_read_eligible_tokens_total{kind=\"turn\"}",
    )
    == 0

  record(
    requests.Turn,
    "{\"inputTokens\":41,\"outputTokens\":0,\"cachedReadTokens\":0,\"cachedWriteTokens\":0,\"thoughtTokens\":0}",
  )
  assert sample("albedo_request_cache_total{kind=\"turn\",result=\"miss\"}")
    == 1
  assert sample(
      "albedo_request_cache_read_eligible_tokens_total{kind=\"turn\"}",
    )
    == 41
  assert sample(
      "albedo_request_optional_reports_total{kind=\"turn\",field=\"reasoning\"}",
    )
    == 1
  assert sample(
      "albedo_request_optional_reports_total{kind=\"turn\",field=\"cache_write\"}",
    )
    == 1

  record(requests.Summarizer, "{\"inputTokens\":11}")
  record(requests.Summarizer, "{\"outputTokens\":3,\"cachedReadTokens\":8}")
  record(
    requests.Summarizer,
    "{\"inputTokens\":0,\"outputTokens\":6,\"cachedReadTokens\":3,\"cachedWriteTokens\":5,\"thoughtTokens\":4}",
  )
  assert sample(
      "albedo_request_usage_total{kind=\"summarizer\",report=\"missing\"}",
    )
    == 2
  assert sample("albedo_request_input_tokens_total{kind=\"summarizer\"}") == 8
  assert sample("albedo_request_output_tokens_total{kind=\"summarizer\"}") == 6
  assert sample("albedo_request_cache_read_tokens_total{kind=\"summarizer\"}")
    == 3
  assert sample("albedo_request_cache_write_tokens_total{kind=\"summarizer\"}")
    == 5
  assert sample("albedo_request_reasoning_tokens_total{kind=\"summarizer\"}")
    == 4
}

pub fn consumption_counts_committed_attempts_by_kind_and_cache_coverage_test() -> Nil {
  use ledger <- with_ledger()
  // Refuse the spend update *after* the request insert, as in spend_test.
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_spend BEFORE UPDATE OF usage_spent ON sessions BEGIN SELECT RAISE(ABORT, 'rejected spend'); END",
      [],
    )

  use hit <- albedo_property.run(5, partial_hit())
  use registry <- metrics_fixture.record()
  let sample = metrics_fixture.sample(registry, _)
  let tokens = fn(kind, field) {
    sample(
      "albedo_request_" <> field <> "_tokens_total{kind=\"" <> kind <> "\"}",
    )
  }
  let cache = fn(kind, result) {
    sample(
      "albedo_request_cache_total{kind=\""
      <> kind
      <> "\",result=\""
      <> result
      <> "\"}",
    )
  }
  let usage_report = fn(kind, report) {
    sample(
      "albedo_request_usage_total{kind=\""
      <> kind
      <> "\",report=\""
      <> report
      <> "\"}",
    )
  }
  let record = fn(kind, usage) {
    let assert Ok(_) = requests.record(ledger, attempt(kind, usage))
    Nil
  }
  // A helper timeout can be caught by the cell. Count ledger results, not
  // just successes, and never attribute another kind or a second check.
  let assert Some(tables) = metrics.delivery()
  let write = delivery.begin(tables, "s", delivery.Write(followup.Discord))
  let assert Some(wait) = helper_trace.start()
  helper_trace.timed_out(wait)
  let assert Some(_) = write(False)
  let turn = attempt(requests.Turn, Some(hit))
  let assert Ok(_) =
    requests.record(
      ledger,
      requests.Call(
        ..turn,
        outcome: requests.Failed(None, "stream interrupted"),
        reported: stream_trace.Reported(
          ..stream_trace.unreported,
          usage: Some(hit),
        ),
      ),
    )
  let assert Error("rejected spend") =
    requests.record(
      ledger,
      requests.Call(
        ..turn,
        usage: Some(Usage(99, 7, Some(99), None, None, None, None)),
        reported: stream_trace.Reported(
          ..stream_trace.unreported,
          cost: Some(albedo_model.Cost(Some(0.25), None, None)),
        ),
      ),
    )
  record(
    requests.Turn,
    Some(Usage(17, 2, Some(0), Some(9), None, None, Some(0))),
  )
  record(requests.Turn, Some(Usage(11, 5, None, Some(0), None, None, None)))
  record(
    requests.Background,
    Some(Usage(23, 1, Some(23), None, None, None, None)),
  )
  record(
    requests.Background,
    Some(Usage(7, 3, Some(8), None, None, None, None)),
  )
  record(requests.Summarizer, None)
  record(requests.Title, Some(Usage(0, 0, None, None, None, None, None)))
  record(requests.Side, Some(Usage(41, -1, Some(2), None, None, None, None)))
  record(requests.Side, Some(Usage(-1, 13, None, None, None, None, None)))

  assert sample("albedo_request_record_failures_total{kind=\"turn\"}") == 1
  record(requests.Turn, None)
  let check = delivery.Read(followup.Discord)
  let assert Some(_) = delivery.begin(tables, "different", check)(True)
  let assert Some(_) = delivery.begin(tables, "s", check)(False)
  let assert Some(_) = delivery.begin(tables, "s", check)(True)
  let value = metrics_fixture.value(registry, _)
  assert value(metric.DiscordTimeout) == 1
  assert value(metric.DeliveryNext(followup.Discord, metric.Check, True)) == 1
  assert value(metric.DeliveryNext(followup.Discord, metric.Check, False)) == 0
  assert value(metric.DeliveryReported(followup.Discord)) == 3
  assert value(metric.DeliveryFailed(followup.Discord)) == 1
  assert value(metric.DeliveryMissing(followup.Discord)) == 1
  assert value(metric.DeliveryInput(followup.Discord)) == hit.input_tokens + 28
  assert value(metric.DeliveryOutput(followup.Discord)) == hit.output_tokens + 7
  assert usage_report("turn", "present") == 3
  assert cache("turn", "hit") == 1
  assert cache("turn", "miss") == 1
  assert cache("turn", "unreported") == 1
  // Input includes reads and writes already. Neither TTL subtotals nor
  // reasoning are additive, and only known reads contribute eligible input.
  let assert Some(writes) = hit.cache_creation_tokens
  assert tokens("turn", "input") == hit.input_tokens + 17 + 11
  assert tokens("turn", "output") == hit.output_tokens + 2 + 5
  assert tokens("turn", "cache_read_eligible") == hit.input_tokens + 17
  assert Some(tokens("turn", "cache_read")) == hit.cached_input_tokens
  assert tokens("turn", "cache_write") == writes + 9
  assert Some(tokens("turn", "reasoning")) == hit.reasoning_tokens
  // An explicit zero establishes coverage without increasing token totals.
  assert sample(
      "albedo_request_optional_reports_total{kind=\"turn\",field=\"reasoning\"}",
    )
    == 2
  assert sample(
      "albedo_request_optional_reports_total{kind=\"turn\",field=\"cache_write\"}",
    )
    == 3

  // A fully cached input qualifies. An impossible read excludes that input
  // from the cache ratio but not from total consumption.
  assert cache("background", "hit") == 1
  assert cache("background", "invalid") == 1
  assert tokens("background", "input") == 30
  assert tokens("background", "cache_read") == 23
  assert tokens("background", "cache_read_eligible") == 23

  assert usage_report("summarizer", "missing") == 1
  assert cache("summarizer", "unreported") == 0
  assert usage_report("title", "present") == 1
  assert usage_report("side", "invalid") == 2
  assert tokens("side", "input") == 0
  assert tokens("side", "output") == 0
  assert cache("side", "hit") == 0
}
