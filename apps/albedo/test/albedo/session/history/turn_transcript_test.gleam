//// What a turn leaves in the transcript and sends next when its provider
//// stream stops, breaks, or says nothing.
////
//// Defects: streamed text or thinking lost on a stop; a broken stream that
//// showed output retried from scratch (its output duplicated or lost)
//// instead of resumed; an empty broken attempt not retried; a loop's repeats
//// kept in the history; thinking sent back to the provider; a turn of only
//// reasoning ending silently, or the same request sent again instead of one
//// nudge; the nudge kept in history.
//// These run the real session actor, model loop, and store, with only the
//// provider scripted (`support/turn_harness`): the end-to-end versions
//// differed only in the HTTP provider fixture.

import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

const nudge = "your previous response ended with no reply and no tool call"

const loop_note = "Do not continue that text"

const continue_note = "Continue from where it stopped"

const stop_note = "The user stopped this response here."

fn texts(inputs: List(types.Input)) -> List(String) {
  list.map(inputs, string.inspect)
}

fn transcript_text(harness: h.Harness) -> List(String) {
  list.map(h.transcript(harness), h.describe)
}

fn count_containing(items: List(String), needle: String) -> Int {
  list.count(items, string.contains(_, needle))
}

fn reasoning_only() -> h.Reply {
  h.Reply([types.ThinkingDelta("pondering quietly")], h.Ends(h.text_turn("")))
}

pub fn a_broken_stream_resumes_from_what_it_showed_test() -> Nil {
  let harness =
    h.start(
      [
        h.Reply(
          [
            types.ThinkingDelta("first thoughts"),
            types.TextDelta(0, 0, "half an ans"),
          ],
          h.Fails(types.UnexpectedEnd),
        ),
        h.text("finished answer"),
      ],
      [],
    )
  let _ = h.say(harness, "answer me")
  h.idle(harness, 20_000)
  let assert [first, second] = h.requests(harness)
  let sent = texts(second.input)
  // The resumed request carries the partial answer, then the note, and no
  // thinking.
  let assert [_, partial, note] = sent
  assert string.contains(partial, "half an ans")
  assert string.contains(note, continue_note)
  assert count_containing(sent, "first thoughts") == 0
  assert list.length(first.input) == 1
  let kept = transcript_text(harness)
  assert count_containing(kept, "half an ans") == 1
  assert count_containing(kept, "first thoughts") == 1
  assert count_containing(kept, continue_note) == 1
  assert count_containing(kept, "finished answer") == 1
  h.stop(harness)
}

/// `said`, and then dots until the stream is stopped.
fn stuck_on_dots(said: String) -> h.Reply {
  h.Reply(
    [
      types.TextDelta(0, 0, said),
      ..list.repeat(types.TextDelta(0, 0, ".\n\n"), 5000)
    ],
    h.Ends(h.text_turn("never reached")),
  )
}

/// The retry note must stay before the answer, even after a restart. A
/// provider that kept the conversation can then continue it by id.
pub fn a_first_loop_leaves_only_its_note_before_the_answer_test() -> Nil {
  let saved = types.Turn(..h.text_turn("saved"), thread: Some("r1"))
  let harness =
    h.start_with_catalog(
      [
        stuck_on_dots("saving it now "),
        h.Reply([], h.Ends(saved)),
        h.text("ok"),
      ],
      [],
      h.Catalog([#(h.keeping, [])], None),
    )
  let _ = h.say(harness, "save the game")
  h.idle(harness, 20_000)
  let harness = h.restart(harness)
  let _ = h.say(harness, "play on")
  h.idle(harness, 20_000)
  let assert [first, second, third] = h.requests(harness)
  let assert [types.User(note), ..earlier] = list.reverse(second.input)
  assert list.reverse(earlier) == first.input
  assert string.contains(note, loop_note)
  assert list.take(third.input, 2) == second.input
  assert third.options.thread == Some(types.ContinueThread("r1"))
  let kept = transcript_text(harness)
  assert list.length(kept) == 5
  assert count_containing(kept, loop_note) == 1
  assert count_containing(kept, "saving it now") == 0
  assert count_containing(kept, "saved") == 1
  h.stop(harness)
}

/// One that does it again keeps what it wrote before the dots, and is told
/// not to go on with them.
pub fn a_reply_stuck_on_dots_twice_is_cut_off_and_goes_on_test() -> Nil {
  let harness =
    h.start(
      [
        stuck_on_dots("right, now "),
        stuck_on_dots("saving it now "),
        h.text("saved"),
      ],
      [],
    )
  let _ = h.say(harness, "save the game")
  h.idle(harness, 20_000)
  let assert [_, second, third] = h.requests(harness)
  assert list.take(third.input, 2) == second.input
  let sent = texts(third.input)
  let assert [_, first_note, partial, note] = sent
  assert string.contains(first_note, loop_note)
  assert string.contains(partial, "saving it now")
  assert count_containing(sent, "right, now") == 0
  assert list.length(string.split(partial, ".\\n\\n")) == 2
  assert string.contains(note, loop_note)
  let kept = transcript_text(harness)
  assert count_containing(kept, loop_note) == 2
  assert count_containing(kept, continue_note) == 0
  assert count_containing(kept, "never reached") == 0
  assert count_containing(kept, "saved") == 1
  h.stop(harness)
}

/// A chat stream that ends with `[DONE]` before any finish reason, having
/// shown nothing, is sent again unchanged and leaves no trace.
pub fn an_empty_broken_attempt_is_sent_again_unchanged_test() -> Nil {
  let harness =
    h.start(
      [h.Reply([], h.Fails(types.UnexpectedEnd)), h.text("finished answer")],
      [],
    )
  let _ = h.say(harness, "answer me")
  h.idle(harness, 20_000)
  let assert [first, second] = h.requests(harness)
  assert first.input == second.input
  let kept = transcript_text(harness)
  assert list.length(kept) == 2
  assert count_containing(kept, continue_note) == 0
  h.stop(harness)
}

pub fn a_stop_keeps_streamed_thinking_and_text_for_the_next_turn_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply(
          [
            types.ThinkingDelta("weighing the options"),
            types.TextDelta(0, 0, "partial visible answer"),
          ],
          h.Hangs(reached),
        ),
        h.text("ok"),
      ],
      [],
    )
  let _ = h.say(harness, "think for a while")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)
  let kept = transcript_text(harness)
  assert count_containing(kept, "weighing the options") == 1
  assert count_containing(kept, "partial visible answer") == 1
  assert count_containing(kept, stop_note) == 1
  let _ = h.say(harness, "go on")
  h.idle(harness, 20_000)
  let assert Ok(last) = list.last(h.requests(harness))
  let sent = texts(last.input)
  // The partial answer is followed by the stop note, and thinking stays out.
  let assert [_, partial, note, _] = sent
  assert string.contains(partial, "partial visible answer")
  assert string.contains(note, stop_note)
  assert count_containing(sent, "weighing the options") == 0
  h.stop(harness)
}

pub fn a_turn_of_only_reasoning_is_asked_once_for_its_answer_test() -> Nil {
  let harness = h.start([reasoning_only(), h.text("the answer")], [])
  let _ = h.say(harness, "what now")
  h.idle(harness, 20_000)
  let assert [first, second] = h.requests(harness)
  // The nudge goes out after the same history and is never kept.
  let assert [nudged, ..earlier] = list.reverse(second.input)
  assert list.reverse(earlier) == first.input
  assert string.contains(string.inspect(nudged), nudge)
  let kept = transcript_text(harness)
  assert count_containing(kept, nudge) == 0
  assert count_containing(kept, "the answer") == 1
  h.stop(harness)
}

pub fn a_model_that_stays_silent_ends_the_turn_with_an_error_test() -> Nil {
  let harness = h.start([reasoning_only(), reasoning_only()], [])
  let _ = h.say(harness, "what now")
  h.idle(harness, 20_000)
  assert list.length(h.requests(harness)) == 2
  let summary = h.session_summary(harness)
  assert string.contains(
    string.inspect(summary.activity.lines),
    "ended its turn without a reply",
  )
  h.stop(harness)
}

// Generated reply sequences.

type Shape {
  Answer
  Reasoning
  EmptyBreak
  PartialBreak
  Refusal
}

fn reply(shape: Shape, index: Int) -> h.Reply {
  let label = "answer" <> string.repeat("!", index)
  case shape {
    Answer -> h.text(label)
    Reasoning -> reasoning_only()
    EmptyBreak -> h.Reply([], h.Fails(types.UnexpectedEnd))
    PartialBreak ->
      h.Reply(
        [types.TextDelta(0, 0, "partial" <> label)],
        h.Fails(types.UnexpectedEnd),
      )
    Refusal ->
      h.Reply([], h.Fails(types.Refused(types.ContextTooLong, None, "no room")))
  }
}

fn shapes() -> Generator(List(Shape)) {
  qcheck.generic_list(
    qcheck.from_generators(qcheck.return(Answer), [
      qcheck.return(Reasoning),
      qcheck.return(EmptyBreak),
      qcheck.return(PartialBreak),
      qcheck.return(Refusal),
    ]),
    qcheck.bounded_int(1, 3),
  )
}

/// Whatever a provider's replies are, the turn settles, every request
/// carries each salvaged answer at most once, nothing streamed twice is kept
/// twice, and the nudge never reaches the transcript.
pub fn any_reply_sequence_settles_without_duplicating_output_test() -> Nil {
  // Each retry waits out real backoff, so the gate runs few cases; a final
  // answer keeps a short script from running into the whole ladder.
  use shapes <- albedo_property.run(4, shapes())
  let replies = list.append(list.index_map(shapes, reply), [h.text("closing")])
  let harness = h.start(replies, [])
  let _ = h.say(harness, "go")
  h.idle(harness, 30_000)
  let kept = transcript_text(harness)
  assert count_containing(kept, nudge) == 0
  list.index_map(shapes, fn(_, index) {
    let label = "answer" <> string.repeat("!", index) <> "\""
    assert count_containing(kept, label) <= 1
  })
  list.each(h.requests(harness), fn(request) {
    let sent = texts(request.input)
    list.index_map(shapes, fn(_, index) {
      let label = "partialanswer" <> string.repeat("!", index) <> "\""
      assert count_containing(sent, label) <= 1
    })
  })
  // Nothing is sent after a reply that ends the turn.
  assert list.length(h.requests(harness)) <= list.length(shapes) + 1
  h.stop(harness)
}
