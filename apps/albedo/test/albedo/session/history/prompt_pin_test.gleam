//// The system prompt a session sent stays pinned while the provider may hold
//// it cached: a reload or a restart that changes the capabilities sends a
//// capabilities note instead, and the pin goes once the cache has run out or
//// the next compaction runs.
////
//// Defects: a prompt replaced while a request may have kept it cached, though
//// the request was stopped, went out beside the turn, or used another model; a
//// pin that survives compaction or a cache that ran out; a note that repeats
//// on every restart, quotes a skill's body, or contradicts the sent prompt. On the in-process turn harness with the skills and rolling
//// extensions and a workspace skill the test edits; `h.restart` stops the
//// session actor and starts another on the same store.

import albedo/generated/sql/records/history/conversation_sql
import albedo/records/history/conversation
import albedo/records/history/prompt_pins
import albedo/runtime
import albedo/session
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_clock
import albedo_ext_commands
import albedo_ext_instructions
import albedo_ext_rolling
import albedo_ext_skills
import albedo_file
import albedo_model as types
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_wire/sessions as wire
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

fn skill(harness: h.Harness, name: String, description: String) -> Nil {
  let path = harness.workspace <> "/.agents/skills/" <> name <> "/SKILL.md"
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) =
    albedo_file.write_private(path, <<
      "---\nname: ",
      name:utf8,
      "\ndescription: ",
      description:utf8,
      "\n---\nBODY_MUST_NOT_AUTOLOAD\n",
    >>)
  Nil
}

fn turn(harness: h.Harness, prompt: String) -> types.Request {
  h.push(harness, [h.text("older conversation summary")])
  let _ = h.say(harness, prompt)
  h.idle(harness, 20_000)
  let assert Ok(last) =
    h.requests(harness)
    |> list.filter(fn(request) { !h.is_title(request) })
    |> list.last
  last
}

fn notes(request: types.Request) -> List(String) {
  list.filter_map(request.input, fn(input) {
    case input {
      types.User(text) ->
        case string.contains(text, "origin=\"capabilities changed\"") {
          True -> Ok(text)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

pub fn the_sent_system_prompt_stays_until_compaction_test() -> Nil {
  let harness =
    h.start([], [
      albedo_ext_commands.extension(),
      albedo_ext_skills.extension(),
      albedo_ext_rolling.extension(),
    ])
  skill(harness, "demo", "first description")
  let first = turn(harness, "first turn")
  let assert Some(sent) = first.instructions
  assert string.contains(sent, "first description")

  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after reload")
  assert reloaded.instructions == Some(sent)
  let assert [note] = notes(reloaded)
  assert string.contains(note, "updated description")
  let changed =
    string.split(note, "\n") |> list.filter(string.contains(_, "description"))
  let assert [removed, added] = changed
  assert string.starts_with(removed, "- ")
  assert string.contains(removed, "first description")
  assert string.starts_with(added, "+ ")
  assert !string.contains(note, "BODY_MUST_NOT_AUTOLOAD")

  // A change made while no actor ran reaches the next one as a note, once.
  session.close(harness.session)
  skill(harness, "demo", "edited while stopped")
  let harness = h.reopen(harness)
  let restarted = turn(harness, "after restart")
  assert restarted.instructions == Some(sent)
  let restarted_notes = notes(restarted)
  assert list.count(restarted_notes, string.contains(_, "edited while stopped"))
    == 1
  let harness = h.restart(harness)
  let again = turn(harness, "unchanged restart")
  assert again.instructions == Some(sent)
  assert notes(again) == restarted_notes

  h.push(harness, list.repeat(h.text("older conversation summary"), 4))
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  let released = turn(harness, "after compaction")
  let assert Some(instructions) = released.instructions
  assert string.contains(instructions, "edited while stopped")
  assert !string.contains(instructions, "first description")
  let later = turn(harness, "pin stays released")
  assert later.instructions == Some(instructions)
  h.stop(harness)
}

fn with_skills() -> h.Harness {
  let harness =
    h.start([], [albedo_ext_commands.extension(), albedo_ext_skills.extension()])
  skill(harness, "demo", "first description")
  harness
}

fn warm_until(harness: h.Harness) -> Option(Int) {
  let assert Ok([until]) =
    store.query(
      runtime.ledger(harness.host),
      conversation_sql.prompt_warm_until(_, harness.id),
    )
  until
}

fn cache_ends(harness: h.Harness, at: Int) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      runtime.ledger(harness.host),
      "UPDATE sessions SET prompt_warm_until = ? WHERE id = ?",
      [sqlight.int(at), sqlight.text(harness.id)],
    )
  Nil
}

/// Moves the saved end of the prompt's cache to now, as if its time had passed.
fn cache_runs_out(harness: h.Harness) -> Nil {
  cache_ends(harness, albedo_clock.system_ms())
}

pub fn a_turn_after_the_cache_ran_out_sends_the_current_prompt_test() -> Nil {
  let harness = with_skills()
  let first = turn(harness, "first turn")
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let warm = turn(harness, "the cache is warm")
  assert warm.instructions == first.instructions

  cache_runs_out(harness)
  let cold = turn(harness, "the cache ran out")
  let assert Some(instructions) = cold.instructions
  assert string.contains(instructions, "updated description")
  assert !string.contains(instructions, "first description")
  let assert [quoting, superseding] = notes(cold)
  assert notes(warm) == [quoting]
  assert !string.contains(superseding, "description")

  // The release is saved, so a restart does not bring the old prompt back.
  let harness = h.restart(harness)
  let restarted = turn(harness, "after restart")
  assert restarted.instructions == cold.instructions
  assert notes(restarted) == notes(cold)
  h.stop(harness)
}

pub fn a_change_after_the_cache_ran_out_is_not_quoted_test() -> Nil {
  let harness = with_skills()
  let _ = turn(harness, "first turn")
  cache_runs_out(harness)
  skill(harness, "demo", "current description")
  let assert Ok(_) = session.reload(harness.session)
  let cold = turn(harness, "the cache ran out")
  let assert Some(instructions) = cold.instructions
  assert string.contains(instructions, "current description")
  let assert [note] = notes(cold)
  assert !string.contains(note, "description")
  h.stop(harness)
}

/// A side question sends the pinned prompt beside the turn, and warms its cache
/// before it ends or reports anything.
pub fn a_side_question_in_flight_keeps_the_prompt_test() -> Nil {
  let harness = with_skills()
  let first = turn(harness, "first turn")
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  cache_runs_out(harness)
  let reached = process.new_subject()
  h.push(harness, [h.Reply([], h.Hangs(reached))])
  let assert Ok(_) =
    session.ask_side_question(harness.session, h.uuid_v7(), "what is this?")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  let beside = turn(harness, "beside the side question")
  assert beside.instructions == first.instructions
  h.stop(harness)
}

/// A session opened again holds no composition until a turn prepares one. A
/// reload before that found no prompt to compare with, and replaced the one
/// still cached.
pub fn a_reload_before_the_first_turn_keeps_the_cached_prompt_test() -> Nil {
  let harness = with_skills()
  let first = turn(harness, "first turn")
  let edit_while_unloaded = fn(harness: h.Harness, description) {
    session.close(harness.session)
    runtime.forget_session(harness.host, harness.id)
    skill(harness, "demo", description)
    let harness = h.reopen(harness)
    let assert Ok(_) = session.reload(harness.session)
    harness
  }
  let harness = edit_while_unloaded(harness, "second description")
  let second = turn(harness, "unpinned before")
  assert second.instructions == first.instructions
  let assert [note] = notes(second)
  assert string.contains(note, "second description")

  let harness = edit_while_unloaded(harness, "third description")
  let third = turn(harness, "pinned before")
  assert third.instructions == first.instructions
  let assert [_, note] = notes(third)
  assert string.contains(note, "third description")
  h.stop(harness)
}

/// The end is saved before a call goes out, so one that is stopped counts, and
/// a shorter lifetime afterwards does not bring it forward. Ten minutes are
/// spare for the time a call waits before it is sent.
pub fn the_end_of_the_cache_only_moves_later_test() -> Nil {
  let harness =
    h.start_with_catalog(
      [],
      [],
      h.Catalog([#(h.brief, []), #(h.hourly, []), #("endless", [])], None),
    )
  let switch = fn(model) {
    let assert Ok(False) =
      session.switch_model(harness.session, "test", "scripted", model, None)
    Nil
  }
  assert warm_until(harness) == None
  let before = albedo_clock.system_ms()
  let _ = turn(harness, "five minutes")
  let assert Some(brief) = warm_until(harness)
  assert brief >= before + 900_000
    && brief <= albedo_clock.system_ms() + 900_000

  switch(h.hourly)
  let reached = process.new_subject()
  h.push(harness, [h.Reply([], h.Hangs(reached))])
  let before = albedo_clock.system_ms()
  let _ = h.say(harness, "an hour, stopped before it answers")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  let assert Some(hour) = warm_until(harness)
  assert hour >= before + 4_200_000
    && hour <= albedo_clock.system_ms() + 4_200_000
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)

  switch(h.brief)
  let _ = turn(harness, "five minutes again")
  let assert Some(kept) = warm_until(harness)
  assert kept >= hour

  switch("endless")
  let _ = turn(harness, "no lifetime asked for")
  assert warm_until(harness) == Some(prompt_pins.warm_for_good)
  h.stop(harness)
}

/// A long call is counted from its end too.
pub fn a_call_saves_the_end_of_its_cache_again_as_it_ends_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog(
      [h.Reply([], h.Waits(reached, h.text_turn("done")))],
      [],
      h.Catalog([#(h.hourly, [])], None),
    )
  let _ = h.say(harness, "a long call")
  let assert Ok(release) = process.receive(reached, 20_000)
  cache_runs_out(harness)
  let ended = albedo_clock.system_ms()
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let assert Some(until) = warm_until(harness)
  assert until >= ended + 4_200_000
  h.stop(harness)
}

/// A call whose cache would go unrecorded is not sent at all.
pub fn a_call_is_not_sent_when_its_end_cannot_be_saved_test() -> Nil {
  let harness = with_skills()
  let first = turn(harness, "first turn")
  let sent = list.length(h.requests(harness))
  // The save writes only when it moves the end.
  cache_runs_out(harness)
  let ledger = runtime.ledger(harness.host)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER refuse_end BEFORE UPDATE OF prompt_warm_until ON sessions BEGIN SELECT RAISE(ABORT, 'injected end failure'); END",
      [],
    )
  let _ = h.say(harness, "refused")
  h.idle(harness, 20_000)
  assert list.length(h.requests(harness)) == sent
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER refuse_end", [])
  assert turn(harness, "sent again").instructions == first.instructions
  h.stop(harness)
}

/// Something may send the old prompt between the look at its cache and the
/// change that replaces it, so the change looks again as it is saved.
pub fn a_send_in_between_stops_the_release_test() -> Nil {
  let harness = with_skills()
  let _ = turn(harness, "first turn")
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let ledger = runtime.ledger(harness.host)
  let assert Ok(Some(#(pinned, _)) as pin) =
    prompt_pins.prompt_pin(ledger, harness.id)
  let release = fn(now) {
    conversation.append_capability_update(
      ledger,
      harness.id,
      prompt_pins.ReleaseIfCold(now),
      #(pinned, "tools"),
      transcript.note_row("capabilities changed", "current"),
    )
  }
  let until = albedo_clock.system_ms() + 60_000
  cache_ends(harness, until)
  let rows = list.length(h.transcript(harness))
  assert release(until - 1) == Ok(None)
  assert prompt_pins.prompt_pin(ledger, harness.id) == Ok(pin)
  assert warm_until(harness) == Some(until)
  assert list.length(h.transcript(harness)) == rows
  let assert Ok(Some(_)) = release(until)
  assert prompt_pins.prompt_pin(ledger, harness.id) == Ok(None)
  h.stop(harness)
}

/// A new identity is a new prompt, so how long the old one stays cached must
/// not hold back changes to it.
pub fn a_new_identity_forgets_the_old_prompts_cache_test() -> Nil {
  let harness = with_skills()
  let _ = turn(harness, "first turn")
  assert warm_until(harness) == Some(prompt_pins.warm_for_good)
  let assert Ok(Nil) =
    store.query(
      runtime.ledger(harness.host),
      conversation.reset_persona_prompt_in(_, harness.id),
    )
  assert warm_until(harness) == None
  h.stop(harness)
}

/// A running turn sends the prompt it started with until it ends, so a kernel
/// that arrives meanwhile with another prompt does not release the pin, even
/// when the cache ran out during the turn.
pub fn a_kernel_arriving_mid_turn_keeps_the_prompt_test() -> Nil {
  let harness = with_skills()
  let first = turn(harness, "first turn")
  let reached = process.new_subject()
  let assert h.Reply(events, h.Ends(call)) = h.python("c1", "print(1)")
  h.push(harness, [h.Reply(events, h.Waits(reached, call)), h.text("done")])
  let _ = h.say(harness, "run something")
  let assert Ok(release) = process.receive(reached, 20_000)
  runtime.forget_session(harness.host, harness.id)
  skill(harness, "demo", "updated description")
  // The call that waits saves its end again as it ends, so hold that back.
  let ledger = runtime.ledger(harness.host)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER passed AFTER UPDATE OF prompt_warm_until ON sessions WHEN NEW.prompt_warm_until > 1 BEGIN UPDATE sessions SET prompt_warm_until = 1 WHERE id = NEW.id; END",
      [],
    )
  cache_runs_out(harness)
  process.send(release, Nil)
  h.idle(harness, 60_000)
  assert h.requests(harness)
    |> list.filter(fn(request) { !h.is_title(request) })
    |> list.all(fn(request) { request.instructions == first.instructions })
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER passed", [])
  let assert Ok(Nil) =
    prompt_pins.extend_prompt_warmth(
      ledger,
      harness.id,
      albedo_clock.system_ms() + 60_000,
    )
  let next = turn(harness, "after the kernel arrived")
  assert next.instructions == first.instructions
  let assert [note] = notes(next)
  assert string.contains(note, "updated description")
  h.stop(harness)
}

/// A live kernel keeps the changed prompt loaded even when its note could not
/// be saved. The model was not told, so the next reload tells it, and the
/// cached prompt stays in use throughout.
pub fn a_change_that_cannot_be_saved_is_told_later_test() -> Nil {
  let harness = with_skills()
  h.push(harness, [h.python("c1", "print(1)")])
  let first = turn(harness, "start a kernel")
  let ledger = runtime.ledger(harness.host)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER refuse_note BEFORE INSERT ON transcript BEGIN SELECT RAISE(ABORT, 'injected note failure'); END",
      [],
    )
  skill(harness, "demo", "updated description")
  let assert Ok(refused) = session.reload(harness.session)
  assert refused.warnings != []
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER refuse_note", [])
  assert turn(harness, "untold").instructions == first.instructions

  let assert Ok(_) = session.reload(harness.session)
  let told = turn(harness, "told")
  assert told.instructions == first.instructions
  let assert [note] = notes(told)
  assert string.contains(note, "updated description")
  let harness = h.restart(harness)
  let restarted = turn(harness, "after restart")
  assert restarted.instructions == first.instructions
  assert notes(restarted) == notes(told)
  h.stop(harness)
}

/// The same refusal once the cache ran out: the changed prompt must not go out
/// untold, or the next reload would replace it, warm by then, with the old one.
pub fn a_change_refused_after_the_cache_ran_out_is_told_before_it_is_sent_test() -> Nil {
  let harness = with_skills()
  h.push(harness, [h.python("c1", "print(1)")])
  let _ = turn(harness, "start a kernel")
  let ledger = runtime.ledger(harness.host)
  cache_runs_out(harness)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER refuse_note BEFORE INSERT ON transcript BEGIN SELECT RAISE(ABORT, 'injected note failure'); END",
      [],
    )
  skill(harness, "demo", "updated description")
  let assert Ok(refused) = session.reload(harness.session)
  assert refused.warnings != []
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER refuse_note", [])

  let told = turn(harness, "the cache ran out")
  let assert Some(instructions) = told.instructions
  assert string.contains(instructions, "updated description")
  let assert [note] = notes(told)
  assert !string.contains(note, "description")

  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after another reload")
  assert reloaded.instructions == told.instructions
  assert notes(reloaded) == notes(told)
  let harness = h.restart(harness)
  let restarted = turn(harness, "after restart")
  assert restarted.instructions == told.instructions
  assert notes(restarted) == notes(told)
  h.stop(harness)
}

/// Compaction sends the changed prompt though its note was refused, so a later
/// reload must not take the old one for the prompt the model knows.
pub fn compaction_adopts_a_prompt_whose_note_was_refused_test() -> Nil {
  let harness =
    h.start([], [
      albedo_ext_commands.extension(),
      albedo_ext_skills.extension(),
      albedo_ext_rolling.extension(),
    ])
  skill(harness, "demo", "first description")
  h.push(harness, [h.python("c1", "print(1)")])
  let _ = turn(harness, "start a kernel")
  let _ = turn(harness, "something to compact")
  let _ = turn(harness, "and a little more")
  let ledger = runtime.ledger(harness.host)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER refuse_note BEFORE INSERT ON transcript BEGIN SELECT RAISE(ABORT, 'injected note failure'); END",
      [],
    )
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER refuse_note", [])
  h.push(harness, list.repeat(h.text("older conversation summary"), 4))
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted

  let compacted = turn(harness, "after compaction")
  let assert Some(instructions) = compacted.instructions
  assert string.contains(instructions, "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after another reload")
  assert reloaded.instructions == compacted.instructions
  h.stop(harness)
}

/// A pin starts at the head compaction left. Releasing the pin before it reset
/// that head after the compacted request had reported it, so the next pin
/// started at none and the first turn dropped it as if history had been
/// compacted again.
pub fn a_change_after_compaction_keeps_the_prompt_sent_since_test() -> Nil {
  let harness =
    h.start([], [
      albedo_ext_commands.extension(),
      albedo_ext_skills.extension(),
      albedo_ext_rolling.extension(),
    ])
  skill(harness, "demo", "first description")
  let _ = turn(harness, "first turn")
  let _ = turn(harness, "something to compact")
  let _ = turn(harness, "and a little more")
  skill(harness, "demo", "second description")
  let assert Ok(_) = session.reload(harness.session)
  h.push(harness, [h.text("older conversation summary")])
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted

  // A side question sends the prompt compaction adopted, before any turn does.
  let reached = process.new_subject()
  h.push(harness, [h.Reply([], h.Hangs(reached))])
  let assert Ok(_) =
    session.ask_side_question(harness.session, h.uuid_v7(), "what is this?")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  let assert Ok(side) = list.last(h.requests(harness))
  let assert Some(sent) = side.instructions
  assert string.contains(sent, "second description")

  skill(harness, "demo", "third description")
  let assert Ok(_) = session.reload(harness.session)
  let next = turn(harness, "after another change")
  assert next.instructions == Some(sent)
  let assert Ok(note) = list.last(notes(next))
  assert string.contains(note, "third description")
  h.stop(harness)
}

/// A rewind can remove an earlier note, so the newest one tells every way the
/// current prompt differs from the sent one, not only the latest change.
pub fn each_note_tells_every_difference_test() -> Nil {
  let harness = with_skills()
  let _ = turn(harness, "first turn")
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  skill(harness, "another", "second skill")
  let assert Ok(_) = session.reload(harness.session)
  let assert Ok(newest) = list.last(notes(turn(harness, "after both")))
  assert string.contains(newest, "updated description")
  assert string.contains(newest, "second skill")

  skill(harness, "demo", "first description")
  let assert Ok(_) = session.reload(harness.session)
  let assert Ok(newest) = list.last(notes(turn(harness, "one undone")))
  assert !string.contains(newest, "updated description")
  assert string.contains(newest, "second skill")
  h.stop(harness)
}

/// A reload while no kernel runs announced the change twice: the reload
/// saved no known prompt without a composition, so the kernel the next turn
/// opened found the old prompt and recorded a second note.
pub fn a_reload_without_a_kernel_sends_one_note_test() -> Nil {
  let harness =
    h.start([], [albedo_ext_commands.extension(), albedo_ext_skills.extension()])
  skill(harness, "demo", "first description")
  let first = turn(harness, "first turn")
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after reload")
  assert reloaded.instructions == first.instructions
  let assert [note] = notes(reloaded)
  assert string.contains(note, "updated description")
  h.stop(harness)
}

fn write(harness: h.Harness, name: String, text: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(harness.workspace <> "/" <> name, <<text:utf8>>)
  Nil
}

fn index(text: String, needle: String) -> Int {
  let assert Ok(#(before, _)) = string.split_once(text, needle)
  string.length(before)
}

/// A workspace SYSTEM.md replaces albedo's base prompt, and APPEND_SYSTEM.md
/// lands after the extension context and before the project's instructions.
/// A reload sends a new SYSTEM.md as the prompt, whatever is cached. A new
/// APPEND_SYSTEM.md is pinned like the rest: a reload sends it as a note, and
/// compaction sends it as the prompt.
pub fn workspace_system_files_replace_the_base_and_append_before_instructions_test() -> Nil {
  let harness =
    h.start([], [
      albedo_ext_commands.extension(),
      albedo_ext_instructions.extension(),
      albedo_ext_rolling.extension(),
    ])
  write(harness, "SYSTEM.md", "CUSTOM_BASE_ONLY")
  write(harness, "APPEND_SYSTEM.md", "CUSTOM_APPEND_ONLY")
  write(harness, "AGENTS.md", "PROJECT_CONVENTION_ONLY")
  let first = turn(harness, "inspect system files")
  let assert Some(sent) = first.instructions
  assert string.starts_with(sent, "CUSTOM_BASE_ONLY\n")
  assert !string.contains(
    sent,
    "You are a coding agent operating inside albedo",
  )
  assert index(sent, "<extension-context name=")
    < index(sent, "CUSTOM_APPEND_ONLY")
  assert index(sent, "CUSTOM_APPEND_ONLY")
    < index(sent, "PROJECT_CONVENTION_ONLY")

  write(harness, "SYSTEM.md", "NEW_BASE_ONLY")
  let assert Ok(_) = session.reload(harness.session)
  let replaced = turn(harness, "after system file reload")
  let assert Some(sent) = replaced.instructions
  assert string.starts_with(sent, "NEW_BASE_ONLY\n")
  assert string.contains(sent, "CUSTOM_APPEND_ONLY")
  assert !string.contains(string.inspect(replaced), "CUSTOM_BASE_ONLY")

  write(harness, "APPEND_SYSTEM.md", "NEW_APPEND_ONLY")
  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after append file reload")
  assert reloaded.instructions == Some(sent)
  let assert Ok(note) = list.last(notes(reloaded))
  assert string.contains(note, "NEW_APPEND_ONLY")
  assert !string.contains(note, "BASE_ONLY")

  h.push(harness, list.repeat(h.text("older conversation summary"), 4))
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  let released = turn(harness, "after compaction")
  let assert Some(current) = released.instructions
  assert string.starts_with(current, "NEW_BASE_ONLY\n")
  assert string.contains(current, "NEW_APPEND_ONLY")
  assert !string.contains(current, "CUSTOM_APPEND_ONLY")
  h.stop(harness)
}

/// A SYSTEM.md that appears, loses its end or goes away replaces the base
/// prompt each time, live or across a restart, and even when an earlier
/// change left the old prompt pinned. Appending it to the old one would leave
/// the model with both.
pub fn a_changed_system_file_replaces_the_sent_base_test() -> Nil {
  let harness =
    h.start([], [albedo_ext_commands.extension(), albedo_ext_skills.extension()])
  let base = "You are a coding agent operating inside albedo"
  let opens = fn(request: types.Request, text: String) {
    string.starts_with(option.unwrap(request.instructions, ""), text)
  }
  assert opens(turn(harness, "first turn"), base)
  skill(harness, "demo", "pins the first prompt")
  let assert Ok(_) = session.reload(harness.session)
  assert opens(turn(harness, "pinned"), base)

  write(harness, "SYSTEM.md", "FOLDER_BASE\nFOLDER_END\n")
  let assert Ok(_) = session.reload(harness.session)
  let added = turn(harness, "file added")
  assert opens(added, "FOLDER_BASE\nFOLDER_END\n")
  assert !string.contains(option.unwrap(added.instructions, ""), base)

  write(harness, "SYSTEM.md", "FOLDER_BASE\n")
  let harness = h.restart(harness)
  let trimmed = turn(harness, "file trimmed")
  assert opens(trimmed, "FOLDER_BASE\n")
  assert !string.contains(option.unwrap(trimmed.instructions, ""), "FOLDER_END")

  albedo_file.delete(harness.workspace <> "/SYSTEM.md")
  let assert Ok(_) = session.reload(harness.session)
  let removed = turn(harness, "file removed")
  assert opens(removed, base)
  assert !string.contains(
    option.unwrap(removed.instructions, ""),
    "FOLDER_BASE",
  )
  h.stop(harness)
}

/// Builds that pinned a replaced base saved the old prompt with the new one as
/// known, so nothing looks changed when the session opens again. Its next turn
/// drops the pin.
pub fn a_pin_of_a_replaced_base_goes_at_the_next_turn_test() -> Nil {
  let harness = h.start([], [albedo_ext_commands.extension()])
  write(harness, "SYSTEM.md", "FOLDER_BASE\n")
  let first = turn(harness, "first turn")
  let ledger = runtime.ledger(harness.host)
  let assert Ok(Some(known)) =
    store.query(ledger, prompt_pins.known_prompt_in(_, harness.id))
  let #(prompt_pins.PinnedPrompt(instructions, context), _) = known
  let old =
    prompt_pins.PinnedPrompt(
      string.replace(instructions, "FOLDER_BASE", "HOME_BASE"),
      context,
    )
  let assert Ok(_) =
    conversation.append_capability_update(
      ledger,
      harness.id,
      prompt_pins.Pin(old, 0),
      known,
      transcript.note_row("capabilities changed", "HOME_NOTE"),
    )
  let harness = h.restart(harness)
  assert turn(harness, "after restart").instructions == first.instructions
  h.stop(harness)
}
