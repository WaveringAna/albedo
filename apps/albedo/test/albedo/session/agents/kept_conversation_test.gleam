//// What a session's turns ask of a provider that keeps its conversation, on
//// the real loop and store. The defects: a title, summary or other side call
//// that joins the chain; a chain lost at every step, new message or restart;
//// one continued after a fold; and a history no request can carry that is
//// retried for ever or fails without saying what to do.

import albedo/session
import albedo/support/turn_harness as h
import albedo_ext_rolling
import albedo_ext_rolling/extension as rolling_extension
import albedo_model as types
import albedo_rolling as rolling
import albedo_wire/sessions as wire
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn kept(reply: h.Reply, thread: String) -> h.Reply {
  let assert h.Reply(events, h.Ends(turn)) = reply
  h.Reply(events, h.Ends(types.Turn(..turn, thread: Some(thread))))
}

fn start(replies: List(h.Reply)) -> h.Harness {
  h.start_with_catalog(
    replies,
    [albedo_ext_rolling.extension()],
    h.Catalog([#(h.keeping, [])], None),
  )
}

fn asked(harness: h.Harness) -> List(Option(types.Thread)) {
  list.map(h.requests(harness), fn(request) { request.options.thread })
}

fn turn(harness: h.Harness, prompt: String) -> Nil {
  let _ = h.say(harness, prompt)
  h.idle(harness, 20_000)
}

pub fn turns_continue_across_steps_messages_and_restarts_test() -> Nil {
  let harness =
    start([
      kept(h.text("one"), "r1"),
      // A tool the session lacks is answered without booting a kernel.
      kept(h.call("c1", "missing", "1"), "r2"),
      kept(h.text("two"), "r3"),
      kept(h.text("three"), "r4"),
      kept(h.text("four"), "r5"),
    ])
  turn(harness, "first")
  turn(harness, "second")
  turn(harness, "third")
  let harness = h.restart(harness)
  turn(harness, "fourth")
  assert asked(harness)
    == [
      Some(types.StartThread),
      Some(types.ContinueThread("r1")),
      Some(types.ContinueThread("r2")),
      Some(types.ContinueThread("r3")),
      Some(types.ContinueThread("r4")),
    ]
  // The wire is handed the whole input whatever it is asked to continue.
  let sizes =
    list.map(h.requests(harness), fn(request) { list.length(request.input) })
  assert sizes == list.sort(sizes, int.compare)
  assert list.all(h.title_requests(harness), fn(request) {
    request.options.thread == None
  })
  h.stop(harness)
}

pub fn a_provider_that_keeps_nothing_is_never_asked_to_test() -> Nil {
  let harness = h.start([h.text("one"), h.text("two")], [])
  turn(harness, "first")
  turn(harness, "second")
  assert asked(harness) == [None, None]
  h.stop(harness)
}

pub fn a_fold_starts_a_new_chain_and_its_summary_joins_none_test() -> Nil {
  let harness =
    start([
      kept(h.text("one"), "r1"),
      kept(h.text("two"), "r2"),
      kept(h.text("three"), "r3"),
      kept(h.text("older conversation summary"), "side"),
      kept(h.text("four"), "r4"),
      kept(h.text("five"), "r5"),
    ])
  list.each(["first", "second", "third"], turn(harness, _))
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  list.each(["fourth", "fifth"], turn(harness, _))
  assert list.drop(asked(harness), 3)
    == [None, Some(types.StartThread), Some(types.ContinueThread("r4"))]
  h.stop(harness)
}

const too_large =
  h.Reply(
    [],
    h.Fails(
      types.Refused(
        types.ContextTooLong,
        Some(413),
        "request body exceeds 1000 bytes",
      ),
    ),
  )

/// The automatic summary fails first. The turn still goes out on its own
/// chain, and its 413 forces a fold despite the automatic retry delay.
pub fn a_refused_turn_forces_a_fold_after_a_failed_summary_test() -> Nil {
  let harness =
    h.start_with_catalog(
      [
        kept(h.text("one"), "r1"),
        kept(h.text("two"), "r2"),
        ..list.repeat(too_large, 20)
      ],
      [
        rolling_extension.configured_extension(rolling.Config(
          Some(20_000),
          50,
          10,
        )),
      ],
      h.Catalog([#(h.keeping, [])], None),
    )
  turn(harness, "first" <> string.repeat(" words", 500))
  turn(harness, "second" <> string.repeat(" words", 500))
  turn(harness, "third" <> string.repeat(" words", 8000))
  assert asked(harness)
    == [
      Some(types.StartThread),
      Some(types.ContinueThread("r1")),
      None,
      Some(types.ContinueThread("r2")),
      None,
    ]
  assert string.contains(string.inspect(h.session_summary(harness)), "/shake")
  h.stop(harness)
}

/// A 413 for the whole history, and for the summary that would shorten it.
pub fn a_history_too_large_to_send_ends_and_names_shake_test() -> Nil {
  let harness =
    start([
      kept(h.text("one"), "r1"),
      kept(h.text("two"), "r2"),
      ..list.repeat(too_large, 20)
    ])
  list.each(["first", "second", "third"], turn(harness, _))
  // The turn, then the one summary; neither goes out again.
  assert list.length(h.requests(harness)) == 4
  assert string.contains(string.inspect(h.session_summary(harness)), "/shake")
  h.stop(harness)
}
