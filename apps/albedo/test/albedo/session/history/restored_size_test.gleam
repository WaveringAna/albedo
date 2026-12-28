//// How big a session's first request after a daemon restart is taken to be,
//// when the new build does not send exactly what the old one measured.
////
//// Defects: a build that words a stored fold or the system prompt differently
//// loses the provider's own count, and the estimate that replaces it folds a
//// history far below its trigger; a request past the trigger that no longer
//// folds; a measurement kept for a request that carries other rows. On the
//// in-process turn harness with the rolling strategy in a 200,000-token
//// window. `rewritten` makes the ledger row of the last call read as an older
//// build would have written it.

import albedo/records/storage/requests
import albedo/runtime
import albedo/session
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_ext_rolling
import albedo_model as types
import albedo_sdk/extension
import albedo_wire/sessions as wire
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

const window = 200_000

/// Rolling's default share of `window`.
const trigger = 160_000

/// What an older build would have recorded for the same rows.
const reworded_fold = "projection_hash = 'older', input_chain = '1:older'"

const reworded_prompt = "head_hash = 'older', input_chain = '1:older'"

pub fn a_reworded_fold_keeps_the_measured_size_test() -> Nil {
  assert !folds_after_restart(reworded_fold, 60_000)
}

pub fn a_reworded_prompt_keeps_the_measured_size_test() -> Nil {
  assert !folds_after_restart(reworded_prompt, 60_000)
}

pub fn a_reworded_request_past_the_trigger_still_folds_test() -> Nil {
  assert folds_after_restart(reworded_fold, trigger)
}

/// The prompt is not in what was measured, so all of it counts on top.
pub fn a_reworded_prompt_counts_on_top_of_the_measured_size_test() -> Nil {
  assert !folds_after_restart(reworded_fold, trigger - 1000)
  assert folds_after_restart(reworded_prompt, trigger - 1000)
}

pub fn a_size_measured_over_other_rows_is_not_kept_test() -> Nil {
  // Two inputs fewer ends at the reply before.
  assert folds_after_restart(reworded_fold <> ", inputs = inputs - 2", 60_000)
  assert folds_after_restart(reworded_fold <> ", replaced = 1", 60_000)
}

/// What the measured request carried can shrink afterwards, as when `/shake`
/// drops media from it.
pub fn a_size_above_the_estimate_is_not_kept_test() -> Nil {
  assert !folds_with(reworded_fold, trigger, 5000)
}

/// `folds_with` a history of about 112,000 tokens by the crude measure, which
/// an unsettled route prices past the trigger.
fn folds_after_restart(rewritten: String, reported: Int) -> Bool {
  folds_with(rewritten, reported, 45_000)
}

/// Whether the first turn after a restart folds a session whose last request
/// reported `reported` input tokens, once `rewritten` changed that request's
/// row. Its last two messages have `words` words each.
fn folds_with(rewritten: String, reported: Int, words: Int) -> Bool {
  // A model of its own, so no other test's reports settle its route.
  let model = "restored-size-" <> int.to_string(int.random(1_000_000_000))
  let harness =
    h.start_with_catalog(
      [],
      [albedo_ext_rolling.extension(), windowed()],
      h.Catalog([#(model, [])], None),
    )
  turn(harness, "one", h.text("an answer"))
  turn(harness, "two", h.text("an answer"))
  h.push(harness, [h.text("a summary")])
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  turn(harness, long("three", words), reporting(30_000))
  turn(harness, long("four", words), reporting(reported))
  let before = last_turn(harness)
  let assert Some(folded) = before.replaced
  assert folded > 0

  let assert Ok(Nil) =
    store_fixture.write(
      runtime.ledger(harness.host),
      "UPDATE provider_requests SET " <> rewritten <> " WHERE id = ?",
      [sqlight.int(before.id)],
    )
  let harness = h.restart(harness)
  let written = summaries(harness)
  // A fold takes a reply for each summary it writes before the turn takes one.
  h.push(harness, list.repeat(h.text("a summary or an answer"), 8))
  let _ = h.say(harness, "five")
  h.idle(harness, 20_000)
  let after = last_turn(harness)
  assert after.id != before.id
  let folds = summaries(harness) > written
  h.stop(harness)
  folds
}

fn turn(harness: h.Harness, prompt: String, reply: h.Reply) -> Nil {
  h.push(harness, [reply])
  let _ = h.say(harness, prompt)
  h.idle(harness, 20_000)
}

fn long(name: String, words: Int) -> String {
  name <> string.repeat(" word", words)
}

fn reporting(input: Int) -> h.Reply {
  let answer = h.text_turn("an answer")
  let usage = types.Usage(input, 5, None, None, None, None, None)
  h.Reply(
    [types.TextDelta(0, 0, "an answer")],
    h.Ends(types.Turn(..answer, usage: Some(usage))),
  )
}

fn last_turn(harness: h.Harness) -> requests.Row {
  let assert Ok(Some(#(row, _))) =
    requests.last_turn(runtime.ledger(harness.host), harness.id)
  row
}

fn summaries(harness: h.Harness) -> Int {
  let assert Ok([count]) =
    store_fixture.read(
      runtime.ledger(harness.host),
      "SELECT count(*) FROM provider_requests WHERE session = ? AND kind = 'summarizer'",
      [sqlight.text(harness.id)],
      decode.field(0, decode.int, decode.success),
    )
  count
}

fn windowed() -> extension.Extension {
  extension.Extension(
    "windowed-catalog",
    "gives every model a window",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        lookup: fn(model, _) {
          Some(
            extension.ModelInfo(
              ..extension.blank_model(model, "scripted"),
              context_tokens: Some(window),
            ),
          )
        },
        list: fn(_, _, _) { extension.Unlisted },
        reload: None,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}
