//// The binary ConverseStream pump over real loopback HTTP. A disposable
//// fixture on a random port sends AWS event-stream frames and records when
//// the connection closes. The defects: frames lost or misread across HTTP
//// chunk boundaries; a turn, and so its tool calls, published before clean
//// EOF, after a cancellation, an AWS exception, a broken frame or a cut
//// response; a connection that stays pooled after any of those; a deadline
//// a slow peer can stretch; and a size limit applied after buffering. Socket
//// timing and pooling exist only over a real connection, so the reducer's
//// own properties (converse_stream_test) cannot see these.

import albedo_anthropic/refusal
import albedo_clock
import albedo_ext_bedrock/converse_events.{type Reply}
import albedo_ext_bedrock/converse_http
import albedo_ext_bedrock/converse_http_fixture.{
  type Fixture, Disconnect, Finish, Headers, Raw, ReceiveRequest, Send,
  WatchForClose,
} as peer
import albedo_ext_bedrock/converse_stream
import albedo_model as types
import albedo_model_stream
import albedo_openai
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import qcheck

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

const content_type = "application/vnd.amazon.eventstream"

// ---- whole replies -------------------------------------------------------------

/// A complete reply cut into HTTP chunks anywhere reads as the reducer reads
/// its events, with every callback in order, once the response ends.
pub fn a_converse_reply_arrives_whole_at_any_chunking_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use #(reply, cuts, header) <- albedo_property.run(
    80,
    qcheck.tuple3(
      converse_events.reply(),
      qcheck.generic_list(qcheck.bounded_int(1, 40), qcheck.bounded_int(0, 12)),
      converse_events.one_of([
        content_type,
        "Application/Vnd.Amazon.Eventstream; charset=utf-8",
      ]),
    ),
  )
  peer.clear_events()
  let sends = list.map(chunk(bytes(reply), cuts), Send)
  let fixture =
    peer.start(200, header, list.flatten([[Headers], sends, [Finish]]))
  let result =
    converse_http.exchange(request(fixture), reducer(), keep)
    |> result.map(fn(turn) { types.Turn(..turn, thought_ms: None) })
  peer.stop(fixture)
  assert result == Ok(direct(reply))
  assert peer.events()
    == [types.Responded(200), ..converse_events.expected_events(reply)]
}

// ---- cancelled or broken responses ---------------------------------------------

type FaultScenario =
  #(
    List(peer.Action),
    fn(types.Event) -> types.Control,
    fn(Result(types.Turn, types.Error)) -> Nil,
  )

type Fault {
  /// The caller stops at its nth callback.
  Cancel(Int)
  /// An AWS exception or error frame after the first n frames.
  Exception(Int, Int)
  /// Frame n's message checksum is wrong.
  Corrupt(Int)
  /// Frame n is well framed but unreadable.
  Malformed(Int, Int)
  /// Bytes of an unfinished frame after the whole reply.
  Trailing
  /// The response ends cleanly after n frames.
  Truncate(Int)
  /// The peer drops the connection after n frames.
  Drop(Int)
}

/// AWS failures as frames: message type, name header, name, payload, and
/// the refusal and status the turn must fail with.
const exceptions = [
  #(
    "exception",
    ":exception-type",
    "throttlingException",
    "{\"message\":\"slow\"}",
    "limited",
    None,
  ),
  #(
    "exception",
    ":exception-type",
    "modelStreamErrorException",
    "{\"originalStatusCode\":503}",
    "unavailable",
    Some(503),
  ),
  #(
    "exception",
    ":exception-type",
    "modelStreamErrorException",
    "{}",
    "failed",
    None,
  ),
  #(
    "exception",
    ":exception-type",
    "internalServerException",
    "{}",
    "failed",
    None,
  ),
  #("exception", ":exception-type", "newFailure", "{}", "failed", None),
  #(
    "exception",
    ":exception-type",
    "validationException",
    "{\"message\":\"bad\"}",
    "rejected",
    None,
  ),
  #("error", ":error-code", "InternalFailure", "{}", "failed", None),
]

/// A response that is cancelled, fails, breaks a frame, or ends early never
/// yields a turn, and its connection is closed rather than pooled.
pub fn a_cancelled_or_broken_converse_response_yields_no_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use #(reply, fault) <- albedo_property.run(
    150,
    qcheck.tuple2(converse_events.reply(), fault()),
  )
  peer.clear_events()
  let frames = list.map(converse_events.frames(reply), encode_frame)
  let count = list.length(frames)
  let all = [types.Responded(200), ..converse_events.expected_events(reply)]
  let prefix = fn(n: Int) { list.take(frames, n % { count + 1 }) }
  let #(actions, on_event, check) = case fault {
    Cancel(n) -> cancel_after(n, all, frames)
    Exception(n, row) -> exception_after(n, row, all, prefix)
    Corrupt(n) -> {
      let n = n % count
      let frames =
        list.index_map(frames, fn(frame, index) {
          case index == n {
            True -> corrupt(frame)
            False -> frame
          }
        })
      #([Headers, ..list.append(send_frames(frames), [Finish])], keep, invalid(
        _,
        "CRC mismatch",
      ))
    }
    Malformed(n, variant) -> malformed_frame(n, variant, count, frames)
    Trailing -> #(
      [
        Headers,
        ..list.append(send_frames(list.append(frames, [<<0, 0, 1>>])), [Finish])
      ],
      keep,
      invalid(_, "inside a frame"),
    )
    Truncate(n) -> #(
      [
        Headers,
        ..list.append(send_frames(list.take(frames, n % count)), [Finish])
      ],
      keep,
      fn(result) {
        assert result == Error(types.UnexpectedEnd)
      },
    )
    Drop(n) -> #(
      [Headers, ..list.append(send_frames(prefix(n)), [Disconnect])],
      keep,
      fn(result) {
        let assert Error(types.ConnectionError(_)) = result
        Nil
      },
    )
  }
  let fixture = peer.start(200, content_type, actions)
  let result = converse_http.exchange(request(fixture), reducer(), on_event)
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  check(result)
  assert closed as "a failed response's connection stayed open"
}

/// An empty chunk would end the chunked body.
fn send_frames(parts: List(BitArray)) -> List(peer.Action) {
  case bit_array.concat(parts) {
    <<>> -> []
    bytes -> [Send(bytes)]
  }
}

fn cancel_after(
  n: Int,
  all: List(types.Event),
  frames: List(BitArray),
) -> FaultScenario {
  let n = n % list.length(all)
  #(
    [Headers, ..list.append(send_frames(frames), [Finish])],
    fn(event) {
      peer.record(event)
      case recorded() > n {
        True -> types.Stop
        False -> types.Continue
      }
    },
    fn(result) {
      assert result == Error(types.Cancelled)
      assert peer.events() == list.take(all, n + 1)
    },
  )
}

fn exception_after(
  n: Int,
  row: Int,
  all: List(types.Event),
  prefix: fn(Int) -> List(BitArray),
) -> FaultScenario {
  let assert Ok(#(kind, header, name, payload, reason, status)) =
    list.drop(exceptions, row % list.length(exceptions)) |> list.first
  let failure =
    peer.frame([#(":message-type", kind), #(header, name)], <<payload:utf8>>)
  #(
    [
      Headers,
      ..list.append(send_frames(list.append(prefix(n), [failure])), [Finish])
    ],
    keep,
    fn(result) {
      let assert Error(types.Refused(actual, actual_status, detail)) = result
      assert refusal_name(actual) == reason
      assert actual_status == status
      assert string.contains(detail, name)
      // What came before the failure was still delivered, in order.
      let seen = peer.events()
      assert list.take(all, list.length(seen)) == seen
    },
  )
}

fn malformed_frame(
  n: Int,
  variant: Int,
  count: Int,
  frames: List(BitArray),
) -> FaultScenario {
  let n = n % count
  let assert Ok(bad) =
    list.drop(
      [
        peer.frame([#(":message-type", "event")], <<"{}">>),
        peer.frame([#(":message-type", "unknown")], <<"{}">>),
        peer.frame([#(":message-type", "event"), #(":event-type", "text")], <<
          255,
        >>),
        peer.frame([#(":message-type", "event"), #(":event-type", "text")], <<
          "not JSON",
        >>),
      ],
      variant % 4,
    )
    |> list.first
  let frames =
    list.index_map(frames, fn(frame, index) {
      case index == n {
        True -> bad
        False -> frame
      }
    })
  #([Headers, ..list.append(send_frames(frames), [Finish])], keep, invalid(
    _,
    "",
  ))
}

fn fault() -> qcheck.Generator(Fault) {
  let n = qcheck.bounded_int(0, 40)
  qcheck.from_generators(qcheck.map(n, Cancel), [
    qcheck.map2(n, qcheck.bounded_int(0, 20), Exception),
    qcheck.map(n, Corrupt),
    qcheck.map2(n, qcheck.bounded_int(0, 3), Malformed),
    qcheck.return(Trailing),
    qcheck.map(n, Truncate),
    qcheck.map(n, Drop),
  ])
}

fn invalid(result: Result(types.Turn, types.Error), says: String) -> Nil {
  let assert Error(types.InvalidEvent(reason)) = result
  assert string.contains(reason, says) as reason
}

fn refusal_name(refusal: types.Refusal) -> String {
  case refusal {
    types.RateLimited(_) -> "limited"
    types.Unavailable -> "unavailable"
    types.Failed -> "failed"
    types.Rejected -> "rejected"
    other -> string.inspect(other)
  }
}

fn corrupt(frame: BitArray) -> BitArray {
  let n = bit_array.byte_size(frame) - 4
  let assert <<prefix:bytes-size(n), checksum:size(32)>> = frame
  let checksum = { checksum + 1 } % 0x100000000
  <<prefix:bits, checksum:size(32)>>
}

// ---- refused before the body -----------------------------------------------------

/// A response the pump must not read, or a frame over the budget, fails
/// before buffering it and closes the connection; an invalid budget fails
/// before connecting.
pub fn responses_the_pump_cannot_read_fail_and_close_test() -> Nil {
  let too_large = <<8_388_609:size(32), 0:size(32)>>
  let too_large = <<too_large:bits, crc32(too_large):size(32)>>
  use #(status, header, actions, change, expect) <- list.each([
    // Even when the SSE check is off, the body must be an event stream.
    #(
      200,
      "text/event-stream",
      [Headers],
      fn(exchange) {
        albedo_openai.Exchange(..exchange, require_event_stream: False)
      },
      "invalid",
    ),
    #(
      429,
      "application/json",
      [Headers, Send(<<string.repeat("x", 100_000):utf8>>)],
      fn(exchange) { exchange },
      "bounded 429",
    ),
    // AWS frames are at most 8 MiB, whatever the configured budget.
    #(
      200,
      content_type,
      [Headers, Send(too_large)],
      fn(exchange) {
        albedo_openai.Exchange(..exchange, max_event_bytes: 16_777_216)
      },
      "too large",
    ),
    #(
      200,
      content_type,
      [Headers, Send(event("text", string.repeat("x", 1000)))],
      fn(exchange) { albedo_openai.Exchange(..exchange, max_event_bytes: 100) },
      "too large",
    ),
  ])
  let fixture = peer.start(status, header, actions)
  let result =
    converse_http.exchange(change(request(fixture)), reducer(), ignore)
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  let failed = case expect, result {
    "invalid", Error(types.InvalidEvent(reason)) ->
      string.contains(reason, content_type)
    "bounded 429", Error(types.Refused(_, Some(429), body)) ->
      string.code_unit_size(body) == 65_536
    "too large", Error(types.EventTooLarge) -> True
    _, _ -> False
  }
  assert failed as { expect <> ": " <> string.inspect(result) }
  assert closed as expect
}

pub fn an_invalid_budget_fails_before_any_request_test() -> Nil {
  use change <- list.each([
    fn(exchange) { albedo_openai.Exchange(..exchange, max_event_bytes: 1) },
    fn(exchange) { albedo_openai.Exchange(..exchange, timeout_ms: 0) },
    fn(exchange) {
      albedo_openai.Exchange(..exchange, first_event_timeout_ms: Some(0))
    },
  ])
  let fixture = peer.start(200, content_type, [])
  let streamed =
    converse_http.exchange(change(request(fixture)), reducer(), ignore)
  let whole =
    converse_http.exchange_sync(change(request(fixture)), "model", ignore)
  peer.stop(fixture)
  let assert Error(types.InvalidRequest(_)) = streamed
  let assert Error(types.InvalidRequest(_)) = whole
  Nil
}

/// Converse settles at EOF only: a reducer that settles while the response
/// still has bytes to send is refused, and the connection is not pooled.
pub fn a_reducer_that_settles_before_http_eof_is_refused_test() -> Nil {
  let turn = direct(text_reply())
  let early =
    albedo_model_stream.Reducer(
      fn(_) { Ok(#(reducer(), [], Some(turn))) },
      fn() { Ok(turn) },
    )
  let fixture =
    peer.start(200, content_type, [Headers, Send(event("text", "{}"))])
  let result = converse_http.exchange(request(fixture), early, ignore)
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  let assert Error(types.InvalidEvent(reason)) = result
  assert string.contains(reason, "before HTTP EOF")
  assert closed
}

// ---- deadlines -------------------------------------------------------------------

/// The first-event budget runs until the first whole frame: headers that do
/// not come time out as such, an incomplete first frame times out, and a
/// pause after the first frame is not the first-event timeout.
pub fn the_first_event_deadline_ends_at_the_first_whole_frame_test() -> Nil {
  let first = event("messageStart", "{\"role\":\"assistant\"}")
  let assert Ok(partial) = bit_array.slice(first, 0, 11)
  let rest = bytes_after_start(text_reply())
  use #(actions, expected) <- list.each([
    #([], Error(types.Timeout(types.AwaitingHeaders, 200))),
    #(
      [Headers, Send(partial)],
      Error(types.Timeout(types.AwaitingFirstEvent, 200)),
    ),
    #(
      [Headers, Send(first), WatchForClose(250), Send(rest), Finish],
      Ok(direct(text_reply())),
    ),
  ])
  let fixture = peer.start(200, content_type, actions)
  let exchange =
    albedo_openai.Exchange(
      ..request(fixture),
      first_event_timeout_ms: Some(200),
    )
  let outcome = converse_http.exchange(exchange, reducer(), ignore)
  let released = result.is_ok(expected) || peer.await_closed(fixture)
  peer.stop(fixture)
  assert outcome == expected
  assert released as "the timed-out connection stayed open"
}

/// TCP bytes arrive inside the budget, but the last header line does not.
/// An HTTP parser must not restart the first-event clock on each fragment.
pub fn slow_http_header_drips_cannot_extend_the_first_event_deadline_test() -> Nil {
  peer.clear_events()
  let fixture =
    peer.start(200, content_type, [
      Raw(<<"HTTP/1.1 200 fixture\r\n">>),
      WatchForClose(70),
      Raw(<<"content-type: application/vnd.amazon.eventstream\r\n">>),
      WatchForClose(70),
      Raw(<<"transfer-encoding: chunked\r\n">>),
      WatchForClose(70),
      Raw(<<"\r\n">>),
      Send(bytes(text_reply())),
      Finish,
    ])
  let exchange =
    albedo_openai.Exchange(
      ..request(fixture),
      first_event_timeout_ms: Some(200),
    )
  let started = albedo_clock.monotonic_ms()
  let result = converse_http.exchange(exchange, reducer(), keep)
  let elapsed = albedo_clock.monotonic_ms() - started
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  assert result == Error(types.Timeout(types.AwaitingHeaders, 200))
  assert elapsed >= 150 && elapsed < 500
  assert peer.events() == []
  assert closed
}

/// A chunk extension can drip without exposing any AWS frame to the pump.
/// Its partial chunk-size line must share the original absolute deadline.
pub fn slow_http_chunk_line_drips_cannot_extend_the_first_event_deadline_test() -> Nil {
  peer.clear_events()
  let bytes = bytes(text_reply())
  let fixture =
    peer.start(200, content_type, [
      Headers,
      Raw(bit_array.from_string(
        int.to_base16(bit_array.byte_size(bytes)) <> ";fixture=",
      )),
      WatchForClose(150),
      Raw(<<"a">>),
      WatchForClose(150),
      Raw(<<"b">>),
      WatchForClose(150),
      Raw(<<"c">>),
      WatchForClose(150),
      Raw(bit_array.concat([<<"\r\n">>, bytes, <<"\r\n">>])),
      Finish,
    ])
  let exchange =
    albedo_openai.Exchange(
      ..request(fixture),
      first_event_timeout_ms: Some(500),
    )
  let started = albedo_clock.monotonic_ms()
  let result = converse_http.exchange(exchange, reducer(), keep)
  let elapsed = albedo_clock.monotonic_ms() - started
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  assert result == Error(types.Timeout(types.AwaitingFirstEvent, 500))
  assert elapsed >= 450 && elapsed < 850
  assert peer.events() == [types.Responded(200)]
  assert closed
}

/// A complete response may queue while a callback runs. Expiry still wins;
/// neither queued deltas nor tool proposals may be published afterwards.
pub fn expired_first_event_budget_rejects_an_already_queued_response_test() -> Nil {
  peer.clear_events()
  let fixture =
    peer.start(200, content_type, [Headers, Send(bytes(tool_reply())), Finish])
  let exchange =
    albedo_openai.Exchange(
      ..request(fixture),
      first_event_timeout_ms: Some(200),
    )
  let result =
    converse_http.exchange(exchange, reducer(), fn(event) {
      peer.record(event)
      case event {
        types.Responded(_) -> albedo_clock.sleep(250)
        _ -> Nil
      }
      types.Continue
    })
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  assert result == Error(types.Timeout(types.AwaitingFirstEvent, 200))
  assert peer.events() == [types.Responded(200)]
  assert closed
}

/// Thinking time runs from the event before the first reasoning delta to the
/// next other event, and metering still arrives.
pub fn reasoning_time_is_measured_across_the_stream_test() -> Nil {
  peer.clear_events()
  let reply =
    converse_events.Reply(
      [
        converse_events.Reasoning(["hmm"], [], False),
        converse_events.Text(["answer"]),
      ],
      "end_turn",
      1,
      2,
      None,
      None,
    )
  let assert [start_frame, ..rest] =
    list.map(converse_events.frames(reply), encode_frame)
  let assert [thinking, ..rest] = rest
  let fixture =
    peer.start(200, content_type, [
      Headers,
      Send(start_frame),
      WatchForClose(30),
      Send(thinking),
      WatchForClose(30),
      Send(bit_array.concat(rest)),
      Finish,
    ])
  let result = converse_http.exchange(request(fixture), reducer(), keep)
  peer.stop(fixture)
  let assert Ok(turn) = result
  let assert Some(ms) = turn.thought_ms
  assert ms >= 25
  assert list.contains(
    peer.events(),
    types.Metered(converse_events.expected_usage(reply), Some(3)),
  )
}

// ---- connection reuse and the non-streaming operation -----------------------------

/// A response read cleanly to its end leaves the connection for the next
/// request, streamed or not.
pub fn a_clean_response_leaves_its_connection_for_the_next_request_test() -> Nil {
  let whole = <<converse_events.response(tool_reply()):utf8>>
  let streamed = bytes(tool_reply())
  use #(header, body, exchange) <- list.each([
    #(content_type, streamed, fn(exchange) {
      converse_http.exchange(exchange, reducer(), ignore)
    }),
    #("application/json", whole, fn(exchange) {
      converse_http.exchange_sync(exchange, converse_events.model, ignore)
    }),
  ])
  let fixture =
    peer.start(200, header, [
      Headers,
      Send(body),
      Finish,
      ReceiveRequest,
      Headers,
      Send(body),
      Finish,
    ])
  let request =
    albedo_openai.Exchange(
      ..request(fixture),
      first_event_timeout_ms: Some(500),
    )
  let first = exchange(request)
  let second = exchange(request)
  peer.stop(fixture)
  let assert Ok(turn) = first
  assert turn.tool_calls != []
  assert second == first
}

/// The non-streaming operation reads the body under any HTTP framing, meters
/// it once, and fails closed when it is too large or the caller stops or
/// raises while metering.
pub fn a_synchronous_converse_response_is_read_bounded_and_metered_once_test() -> Nil {
  let body = converse_events.response(tool_reply())
  let assert Ok(expected) =
    converse_stream.decode_response_for_model(converse_events.model, body)
  let head = fn(framing) {
    Raw(<<
      "HTTP/1.1 200 fixture\r\ncontent-type: application/json\r\n":utf8,
      framing:utf8,
      "\r\n":utf8,
      body:utf8,
    >>)
  }
  use #(actions, framing) <- list.each([
    #([Headers, Send(<<body:utf8>>), Finish], "chunked"),
    #(
      [
        head(
          "content-length: "
          <> int.to_string(string.code_unit_size(body))
          <> "\r\n",
        ),
        Disconnect,
      ],
      "length",
    ),
    #([head("connection: close\r\n"), Disconnect], "close"),
  ])
  peer.clear_events()
  let fixture = peer.start(200, "application/json", actions)
  let result =
    converse_http.exchange_sync(request(fixture), converse_events.model, keep)
  peer.stop(fixture)
  assert result == Ok(expected) as framing
  let assert Some(usage) = expected.usage
  assert peer.events()
    == [
      types.Responded(200),
      types.Metered(usage, Some(usage.input_tokens + usage.output_tokens)),
    ]
    as framing
}

pub fn a_synchronous_converse_response_fails_closed_test() -> Nil {
  let body = <<converse_events.response(tool_reply()):utf8>>
  use #(actions, budget, on_event, expected) <- list.each([
    #([Headers, Send(<<string.repeat("x", 1000):utf8>>)], 100, ignore, "large"),
    #([Headers, Send(body), Finish], 8_388_608, stop_on_metering, "cancelled"),
    #([Headers, Send(body), Finish], 8_388_608, raise_on_metering, "raised"),
  ])
  let fixture = peer.start(200, "application/json", actions)
  let exchange =
    albedo_openai.Exchange(..request(fixture), max_event_bytes: budget)
  let raised =
    peer.caught_callback(fn() {
      let result =
        converse_http.exchange_sync(exchange, converse_events.model, on_event)
      case expected, result {
        "large", Error(types.EventTooLarge) -> Nil
        "cancelled", Error(types.Cancelled) -> Nil
        _, _ -> panic as { expected <> ": " <> string.inspect(result) }
      }
    })
  let closed = peer.await_closed(fixture)
  peer.stop(fixture)
  assert raised == { expected == "raised" }
  assert closed as expected
}

fn stop_on_metering(event: types.Event) -> types.Control {
  case event {
    types.Metered(..) -> types.Stop
    _ -> types.Continue
  }
}

fn raise_on_metering(event: types.Event) -> types.Control {
  case event {
    types.Metered(..) -> peer.raise_callback()
    _ -> types.Continue
  }
}

// ---- helpers ---------------------------------------------------------------------

fn request(fixture: Fixture) -> albedo_openai.Exchange {
  albedo_openai.Exchange(
    peer.url(fixture),
    [],
    string_tree.new(),
    2000,
    None,
    8 * 1024 * 1024,
    True,
    refusal: refusal.http,
  )
}

fn reducer() -> albedo_model_stream.Reducer {
  converse_stream.reducer_for_model(converse_events.model)
}

/// The turn the reducer reads from the reply's events with no HTTP between.
fn direct(reply: Reply) -> types.Turn {
  let assert Ok(reducer) =
    list.try_fold(converse_events.events(reply), reducer(), fn(reducer, event) {
      result.map(reducer.feed(event), fn(fed) { fed.0 })
    })
  let assert Ok(turn) = reducer.finish()
  turn
}

fn keep(event: types.Event) -> types.Control {
  peer.record(event)
  types.Continue
}

fn ignore(_: types.Event) -> types.Control {
  types.Continue
}

/// How many callbacks have been recorded, leaving them recorded.
fn recorded() -> Int {
  let seen = peer.events()
  list.each(seen, peer.record)
  list.length(seen)
}

fn event(name: String, payload: String) -> BitArray {
  peer.frame([#(":message-type", "event"), #(":event-type", name)], <<
    payload:utf8,
  >>)
}

fn encode_frame(frame: #(String, String)) -> BitArray {
  event(frame.0, frame.1)
}

fn bytes(reply: Reply) -> BitArray {
  bit_array.concat(list.map(converse_events.frames(reply), encode_frame))
}

fn bytes_after_start(reply: Reply) -> BitArray {
  bit_array.concat(list.map(
    list.drop(converse_events.frames(reply), 1),
    encode_frame,
  ))
}

fn chunk(bytes: BitArray, cuts: List(Int)) -> List(BitArray) {
  let size = bit_array.byte_size(bytes)
  case cuts {
    _ if size == 0 -> []
    [] -> [bytes]
    [cut, ..rest] -> {
      let cut = int.min(cut, size)
      let assert Ok(head) = bit_array.slice(bytes, 0, cut)
      let assert Ok(tail) = bit_array.slice(bytes, cut, size - cut)
      [head, ..chunk(tail, rest)]
    }
  }
}

fn text_reply() -> Reply {
  converse_events.Reply(
    [converse_events.Text(["hello"])],
    "end_turn",
    1,
    2,
    None,
    None,
  )
}

fn tool_reply() -> Reply {
  converse_events.Reply(
    [converse_events.Tool("lookup", ["{\"id\":", "\"a\"}"], False, False)],
    "tool_use",
    1,
    2,
    Some(3),
    None,
  )
}
