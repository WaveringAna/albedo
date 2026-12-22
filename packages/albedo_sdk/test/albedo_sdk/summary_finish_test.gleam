//// A summarizer reply that stopped early must never be kept as a summary:
//// a reply a filter blocked keeps nothing, and so does an output limit reached
//// while the reply was still short, which is how a reply ends when its
//// thinking spent the budget. Each provider maps its own stop reasons onto
//// `types.Finish`, and the fake E2E provider can produce only a few of them,
//// so this covers every finish against the one rule they all reach.

import albedo_model as types
import albedo_sdk/compaction
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

pub fn a_finished_reply_is_kept_trimmed_test() -> Nil {
  compaction.reply_text("  remembered  ", types.Complete, None)
  |> should.equal(Ok(compaction.Summary("remembered", False, None)))
  compaction.reply_text("remembered", types.ToolCalls, None)
  |> should.equal(Ok(compaction.Summary("remembered", False, None)))
}

pub fn an_empty_reply_is_empty_whatever_stopped_it_test() -> Nil {
  compaction.reply_text(" ", types.Complete, None)
  |> should.equal(Error(compaction.Unfinished(compaction.empty_summary)))
  compaction.reply_text("", types.OtherFinish("pause_turn"), None)
  |> should.equal(Error(compaction.Unfinished(compaction.empty_summary)))
}

pub fn a_paused_or_blocked_reply_keeps_nothing_test() -> Nil {
  let assert Error(compaction.Unfinished(_)) =
    compaction.reply_text(
      "# Session memory\n\nThe user is ana (DM channel `1560837207336689",
      types.OtherFinish("pause_turn"),
      None,
    )
  list.each(["", "partial"], fn(text) {
    let assert Error(compaction.Unfinished(why)) =
      compaction.reply_text(
        text,
        types.ContentFiltered(Some("cyber"), Some("not allowed")),
        None,
      )
    should.be_true(string.contains(why, "filter"))
    should.be_true(string.contains(why, "(cyber): not allowed"))
  })
}

pub fn a_short_reply_cut_at_its_limit_keeps_nothing_test() -> Nil {
  let assert Error(compaction.Unfinished(_)) =
    compaction.reply_text("a title and half a line", types.LengthLimit, None)
  Nil
}

pub fn a_long_reply_cut_at_its_limit_says_where_it_stopped_test() -> Nil {
  let long = string.repeat("remembered ", 400)
  let assert Ok(kept) = compaction.reply_text(long, types.LengthLimit, None)
  string.starts_with(kept.text, "remembered") |> should.be_true
  should.be_true(string.length(kept.text) > string.length(string.trim(long)))
  kept.cut_off |> should.be_true
  let assert Ok(finished) = compaction.reply_text(long, types.Complete, None)
  finished.cut_off |> should.be_false
  // The flag is the fact: a finished reply that happens to end with the
  // mark's words is not cut off.
  let assert Ok(lookalike) =
    compaction.reply_text(kept.text, types.Complete, None)
  lookalike.cut_off |> should.be_false
}
