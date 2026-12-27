import albedo_sdk/session_info

// What a Claude request's longest-lived cache marks hold is never reported
// by a call that reads them whole: the fade finds it in the request ledger,
// from whichever session last wrote that head, and the E2E fixture provider
// speaks no Claude protocol that could report the TTL-split writes.
import albedo/records/history/conversation
import albedo/records/storage/requests
import albedo/records/storage/stream_trace
import albedo/records/usage/cache_fade.{Fade, Step}
import albedo/runtime
import albedo/support/scratch
import albedo_model as types
import albedo_property
import albedo_sdk/cache_ttl
import albedo_sdk/model_facts
import albedo_sdk/request_history
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleeunit/should
import qcheck

/// The marks Claude requests carry: tools, system prompt, and moving tail
/// all use the one-hour TTL.
const marks = [
  types.CacheMark(types.ToolsSpan, 3600),
  types.CacheMark(types.SystemSpan, 3600),
  types.CacheMark(types.InputSpan(3), 3600),
]

fn claude() -> cache_ttl.Entry {
  cache_ttl.Entry(
    id: "claude",
    layer: "default",
    match: model_facts.anything,
    policy: cache_ttl.Refresh,
    clock: cache_ttl.Request,
    tiers: Some([
      cache_ttl.Tier(300, Some(1.25)),
      cache_ttl.Tier(3600, Some(2.0)),
    ]),
    read: Some(0.1),
    survival: None,
    evidence: cache_ttl.Documented,
    source: "",
    checked: "",
    note: "",
  )
}

fn usage(read: Int, write_5m: Int, write_1h: Int) -> types.Usage {
  types.Usage(
    input_tokens: read + write_5m + write_1h + 10,
    output_tokens: 4,
    cached_input_tokens: Some(read),
    cache_creation_tokens: Some(write_5m + write_1h),
    cache_write_5m_tokens: Some(write_5m),
    cache_write_1h_tokens: Some(write_1h),
    reasoning_tokens: None,
  )
}

fn fade(
  usage: types.Usage,
  measured: fn() -> Option(Int),
) -> Option(cache_fade.Fade) {
  cache_fade.fade(Some(claude()), marks, Some(usage), measured, 1000, 9000)
}

pub fn the_tail_expires_into_the_measured_head_test() -> Nil {
  // The head is read whole with a cached tail after it, as on a fork or a
  // rewound branch: after the one-hour tail expires, only the head the
  // ledger measured is left to read, counted from the send.
  fade(usage(25_000, 3000, 0), fn() { Some(20_000) })
  |> should.equal(Some(Fade(1000, True, [Step(3_600_000, Some(0))])))
  // No call has measured the head: what survives the tail is unknown.
  fade(usage(25_000, 3000, 0), fn() { None })
  |> should.equal(Some(Fade(1000, True, [Step(3_600_000, Some(0))])))
}

pub fn a_call_that_writes_the_head_keeps_all_it_read_test() -> Nil {
  // A changed system prompt: the tools were read, the rest of the head
  // written, so every token read survives the one-hour tail.
  fade(usage(8000, 5000, 14_000), fn() { panic as "the call measured itself" })
  |> should.equal(Some(Fade(1000, True, [Step(3_600_000, Some(0))])))
}

pub fn the_ledger_measures_a_head_across_sessions_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let record = fn(session, profile, model, head, usage) {
    let assert Ok(_) =
      requests.record(
        ledger,
        requests.Call(
          session,
          requests.Turn,
          profile,
          "claude",
          None,
          model,
          None,
          0,
          1,
          requests.Completed,
          Some(usage),
          request_history.Prefix(head, 1, Some(0), None, None),
          marks,
          session <> "-run",
          "",
          stream_trace.Streamed(None, 0, 0, 0),
          stream_trace.unreported,
          None,
          None,
          None,
        ),
      )
    Nil
  }
  let assert Ok(_) = conversation.create(ledger, info("parent"))
  let assert Ok(_) = conversation.create(ledger, info("fork"))
  // The parent wrote the head after reading its tools: 2k + 18k.
  record("parent", "claude", "opus", "head", usage(2000, 500, 18_000))
  // The fork reads it whole, tail and all, which measures nothing.
  record("fork", "claude", "opus", "head", usage(26_000, 700, 0))
  requests.head_tokens(ledger, "claude", "opus", "head")
  |> should.equal(Some(20_000))
  // A rewrite of the same head measures it again; the latest one counts.
  record("fork", "claude", "opus", "head", usage(0, 900, 20_500))
  requests.head_tokens(ledger, "claude", "opus", "head")
  |> should.equal(Some(20_500))
  // Another head, model, or profile has its own measure.
  requests.head_tokens(ledger, "claude", "opus", "other head")
  |> should.equal(None)
  requests.head_tokens(ledger, "claude", "sonnet", "head")
  |> should.equal(None)
  requests.head_tokens(ledger, "anthropic-api", "opus", "head")
  |> should.equal(None)
  runtime.stop(host)
  scratch.remove_database(path)
}

fn info(id: String) -> conversation.Info {
  session_info.Info(
    id,
    "new session",
    "/tmp",
    "claude",
    "opus",
    types.Responses,
    session_info.Idle,
    None,
    None,
    None,
    False,
    None,
    None,
    None,
  )
}

pub fn unmarked_providers_fade_by_their_table_entry_test() -> Nil {
  let unmeasured = fn() { None }
  let evict =
    cache_ttl.Entry(
      ..claude(),
      policy: cache_ttl.Evict,
      clock: cache_ttl.Response,
      tiers: None,
      survival: Some(cache_ttl.Survival(450, Some(3600))),
    )
  // Unknown past typical survival, gone past the bound, from the response.
  cache_fade.fade(
    Some(evict),
    [],
    Some(usage(4096, 0, 0)),
    unmeasured,
    1000,
    9000,
  )
  |> should.equal(
    Some(Fade(9000, False, [Step(450_000, None), Step(3_600_000, Some(0))])),
  )
  // A clock a hit restarts: gone when it runs out.
  cache_fade.fade(
    Some(cache_ttl.Entry(..claude(), tiers: Some([cache_ttl.Tier(1800, None)]))),
    [],
    Some(usage(4096, 0, 0)),
    unmeasured,
    1000,
    9000,
  )
  |> should.equal(Some(Fade(1000, True, [Step(1_800_000, Some(0))])))
  // Nothing known: no fading at all.
  cache_fade.fade(None, [], Some(usage(4096, 0, 0)), unmeasured, 1000, 9000)
  |> should.equal(None)
}

// The rules every fading keeps -----------------------------------------------

type FadeCase {
  FadeCase(
    entry: Option(cache_ttl.Entry),
    marks: List(types.CacheMark),
    usage: Option(types.Usage),
    measured: Option(Int),
    started_ms: Int,
    finished_ms: Int,
  )
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

fn entry_generator() -> qcheck.Generator(Option(cache_ttl.Entry)) {
  use policy <- qcheck.bind(
    pick([
      cache_ttl.Refresh,
      cache_ttl.Fixed,
      cache_ttl.Evict,
      cache_ttl.Unknown,
    ]),
  )
  use clock <- qcheck.bind(pick([cache_ttl.Request, cache_ttl.Response]))
  use tiers <- qcheck.bind(
    qcheck.option_from(qcheck.generic_list(
      pick([300, 1800, 3600]) |> qcheck.map(cache_ttl.Tier(_, None)),
      qcheck.bounded_int(0, 2),
    )),
  )
  use survival <- qcheck.bind(
    qcheck.option_from({
      use typical <- qcheck.bind(qcheck.bounded_int(1, 900))
      use more <- qcheck.map(qcheck.option_from(qcheck.bounded_int(1, 3600)))
      cache_ttl.Survival(typical, option.map(more, fn(more) { typical + more }))
    }),
  )
  use known <- qcheck.map(qcheck.bool())
  case known {
    False -> None
    True ->
      Some(cache_ttl.Entry(..claude(), policy:, clock:, tiers:, survival:))
  }
}

fn usage_generator() -> qcheck.Generator(Option(types.Usage)) {
  qcheck.option_from({
    use read <- qcheck.bind(qcheck.option_from(qcheck.bounded_int(0, 30_000)))
    use write_5m <- qcheck.bind(qcheck.bounded_int(0, 5000))
    use write_1h <- qcheck.map(
      qcheck.option_from(qcheck.bounded_int(0, 20_000)),
    )
    types.Usage(
      ..usage(option.unwrap(read, 0), write_5m, option.unwrap(write_1h, 0)),
      cached_input_tokens: read,
      cache_write_1h_tokens: write_1h,
    )
  })
}

fn fade_case_generator() -> qcheck.Generator(FadeCase) {
  use entry <- qcheck.bind(entry_generator())
  use marks <- qcheck.bind(qcheck.generic_list(
    pick([300, 3600]) |> qcheck.map(types.CacheMark(types.SystemSpan, _)),
    qcheck.bounded_int(0, 3),
  ))
  use usage <- qcheck.bind(usage_generator())
  use measured <- qcheck.bind(qcheck.option_from(qcheck.bounded_int(0, 40_000)))
  use started_ms <- qcheck.bind(qcheck.bounded_int(0, 10_000))
  use took <- qcheck.map(qcheck.bounded_int(0, 10_000))
  FadeCase(entry, marks, usage, measured, started_ms, started_ms + took)
}

/// Whatever the table and the call say: the steps come in time order, the
/// count only falls, never rises above what the call read, and ends at
/// nothing whenever a lifetime bounds it; moving the anchor moves nothing
/// else, and the stored form reads back the same.
pub fn every_fade_only_falls_and_survives_storage_test() -> Nil {
  use case_ <- albedo_property.run(400, fade_case_generator())
  let FadeCase(entry, marks, usage, measured, started_ms, finished_ms) = case_
  let faded =
    cache_fade.fade(
      entry,
      marks,
      usage,
      fn() { measured },
      started_ms,
      finished_ms,
    )
  let bounded =
    marks != []
    || case entry {
      Some(entry) ->
        cache_ttl.clock_tier(entry) != None
        || case entry.survival {
          Some(cache_ttl.Survival(_, Some(_))) -> True
          _ -> False
        }
      None -> False
    }
  case faded {
    None -> {
      // Only a call nothing bounds may have no fading.
      { marks == [] } |> should.be_true
    }
    Some(fade) -> {
      check_fade_steps(fade, usage, bounded)
      fade.anchor_ms
      |> should.equal(case fade.from_start {
        True -> started_ms
        False -> finished_ms
      })
      cache_fade.reanchor(fade, started_ms + 7, finished_ms + 11)
      |> should.equal(
        Fade(..fade, anchor_ms: case fade.from_start {
          True -> started_ms + 7
          False -> finished_ms + 11
        }),
      )
      json.parse(json.to_string(cache_fade.to_json(fade)), cache_fade.decoder())
      |> should.equal(Ok(fade))
    }
  }
}

fn check_fade_steps(
  fade: cache_fade.Fade,
  usage: Option(types.Usage),
  bounded: Bool,
) -> Nil {
  let afters = list.map(fade.steps, fn(step) { step.after_ms })
  afters |> should.equal(list.unique(list.sort(afters, int_compare)))
  let known =
    list.filter_map(fade.steps, fn(step) { option.to_result(step.cached, Nil) })
  known |> should.equal(list.sort(known, fn(a, b) { int_compare(b, a) }))
  let read = case usage {
    Some(types.Usage(cached_input_tokens: Some(read), ..)) -> read
    _ -> 0
  }
  list.all(known, fn(cached) { cached <= read }) |> should.be_true
  let assert Ok(last) = list.last(fade.steps)
  case bounded {
    True -> last.cached |> should.equal(Some(0))
    False -> Nil
  }
}

fn int_compare(a: Int, b: Int) -> order.Order {
  int.compare(a, b)
}
