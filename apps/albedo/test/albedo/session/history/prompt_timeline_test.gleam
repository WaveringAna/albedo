//// A session's prompt value and assistant identity over its history: each
//// change is pinned at the transcript position it was made, so a fork, a
//// rewind and a restart see the value in effect where they cut.
////
//// The contract (robot-docs/session.md, docs/http-sessions.md): a
//// configuration patch of `prompts` or `assistant_name` changes only that
//// field and takes effect from the next request; a fork at a checkpoint
//// starts with the value in effect at that checkpoint; a rewind restores the
//// value in effect at the last kept row and its archive keeps the value it
//// had; a restart keeps the current value. A main prompt replaces the
//// workspace's SYSTEM.md, while extension context always stays.
////
//// Defects: a prompt patch that clears the identity or the reverse; a fork
//// or rewind that takes the session's current value instead of the one at
//// its cut; a rewind archive that loses the discarded value; a request that
//// still sends the old prompt, sends SYSTEM.md beside an explicit one, or
//// drops extension context with it. Generated
//// histories of turns, patches, restarts, forks and rewinds run on the
//// in-process harness against a list of (position, value) boundaries.

import albedo/records/history/conversation
import albedo/records/history/history
import albedo/records/storage/sessions/session_configuration as config
import albedo/records/storage/sessions/session_prompts
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_file
import albedo_model as types
import albedo_property
import albedo_sdk/prompts
import albedo_sdk/session_info
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

type Value {
  Value(system: Option(Int), name: Option(Int))
}

type Op {
  Turn
  SetPrompt(Option(Int))
  SetName(Option(Int))
  Restart
  Fork
  Rewind(pick: Int)
}

type State {
  State(
    harness: h.Harness,
    current: Value,
    /// Each change's transcript position, newest first; position 0 is the
    /// value the session was created with.
    boundaries: List(#(Int, Value)),
    turns: Int,
    branches: Int,
  )
}

const system_file = "LEGACY_SYSTEM_FILE_MARKER"

const extension_context = "<extension-context name="

pub fn prompt_values_follow_their_history_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use ops <- albedo_property.run(
    8,
    albedo_property.sequence(
      [
        #(4, qcheck.return(Turn)),
        #(
          2,
          qcheck.map(qcheck.option_from(qcheck.bounded_int(0, 1)), SetPrompt),
        ),
        #(2, qcheck.map(qcheck.option_from(qcheck.bounded_int(0, 1)), SetName)),
        #(1, qcheck.return(Restart)),
        #(2, qcheck.return(Fork)),
        #(2, qcheck.map(qcheck.bounded_int(0, 40), Rewind)),
      ],
      1,
      12,
    ),
  )
  let harness = h.start([], [])
  write(harness, "SYSTEM.md", system_file)
  let initial = Value(None, None)
  let state =
    list.fold(ops, State(harness, initial, [#(0, initial)], 0, 0), fn(s, op) {
      let s = apply(s, op)
      assert stored(s.harness, s.harness.id) == s.current as string.inspect(op)
      s
    })
  h.stop(state.harness)
}

fn apply(s: State, op: Op) -> State {
  case op {
    Turn -> run_turn(s)
    SetPrompt(system) -> {
      patch(s.harness, Some(option.map(system, prompt_set)), None)
      record(s, Value(..s.current, system:))
    }
    SetName(name) -> {
      patch(s.harness, None, Some(option.map(name, assistant)))
      record(s, Value(..s.current, name:))
    }
    Restart -> State(..s, harness: h.restart(s.harness))
    Fork -> {
      // A fork at every position: each starts with the value then in effect.
      let branches =
        list.fold(positions(s.harness, fn(_) { True }), s.branches, fn(n, at_) {
          let branch = s.harness.id <> "-fork-" <> int.to_string(n)
          let assert Ok(_) =
            history.fork(
              runtime.ledger(s.harness.host),
              [],
              s.harness.id,
              branch,
              at_,
            )
          assert stored(s.harness, branch) == at(s.boundaries, at_)
            as { "fork at " <> int.to_string(at_) }
          n + 1
        })
      State(..s, branches:)
    }
    Rewind(pick) -> rewind_to_prompt(s, pick)
  }
}

fn run_turn(s: State) -> State {
  let prompt = "turn " <> int.to_string(s.turns)
  h.push(s.harness, [h.text("ok")])
  let _ = h.say(s.harness, prompt)
  h.idle(s.harness, 30_000)
  let assert Ok(request) =
    h.requests(s.harness)
    |> list.filter(fn(request) { !h.is_title(request) })
    |> list.last
  let sent = option.unwrap(request.instructions, "")
  assert string.contains(sent, extension_context)
  list.each([0, 1], fn(n) {
    assert string.contains(sent, marker(n)) == { s.current.system == Some(n) }
  })
  assert string.contains(sent, system_file) == { s.current.system == None }
  State(..s, turns: s.turns + 1)
}

fn rewind_to_prompt(s: State, pick: Int) -> State {
  case positions(s.harness, is_turn_prompt) {
    [] -> s
    rows -> {
      let checkpoint = nth(rows, pick)
      // The rewind keeps every row before the checkpoint.
      let through =
        positions(s.harness, fn(_) { True })
        |> list.filter(fn(seq) { seq < checkpoint })
        |> list.last
        |> option.from_result
        |> option.unwrap(0)
      let archive = h.uuid_v7()
      let assert Ok(_) =
        session.rewind(s.harness.session, archive, checkpoint, None)
      let harness = h.reopen(s.harness)
      assert stored(harness, archive) == s.current
      let restored = at(s.boundaries, through)
      State(
        ..s,
        harness:,
        current: restored,
        boundaries: list.filter(s.boundaries, fn(b) { b.0 <= through }),
      )
    }
  }
}

/// A patch appends a note and pins the new value at that note's position.
fn record(s: State, value: Value) -> State {
  let assert Ok(position) = positions(s.harness, fn(_) { True }) |> list.last
  State(..s, current: value, boundaries: [#(position, value), ..s.boundaries])
}

/// The value in effect at `position`: the newest change at or before it.
fn at(boundaries: List(#(Int, Value)), position: Int) -> Value {
  let assert Ok(#(_, value)) =
    list.find(boundaries, fn(boundary) { boundary.0 <= position })
  value
}

fn stored(harness: h.Harness, id: String) -> Value {
  let assert Ok(snapshot) =
    session_prompts.read(runtime.ledger(harness.host), id)
  case snapshot {
    None -> Value(None, None)
    Some(session_info.PromptSnapshot(value, name)) ->
      Value(
        option.then(value, fn(value) { option.then(value.system, index) }),
        option.then(name, fn(name) {
          case name {
            "Guide 0" -> Some(0)
            "Guide 1" -> Some(1)
            _ -> panic as name
          }
        }),
      )
  }
}

fn index(system: String) -> Option(Int) {
  case system == marker(0), system == marker(1) {
    True, _ -> Some(0)
    _, True -> Some(1)
    _, _ -> panic as system
  }
}

fn marker(n: Int) -> String {
  "EXPLICIT_PROMPT_MARKER_" <> int.to_string(n)
}

fn assistant(n: Int) -> String {
  "Guide " <> int.to_string(n)
}

fn prompt_set(n: Int) -> prompts.PromptSet {
  prompts.PromptSet(Some(marker(n)), None, [])
}

fn patch(
  harness: h.Harness,
  value: Option(Option(prompts.PromptSet)),
  name: Option(Option(String)),
) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: None,
        effort: None,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        prompts: value,
        assistant_name: name,
        live_output: None,
      ),
      None,
    )
  Nil
}

/// The transcript positions of the rows `keep` selects, oldest first.
fn positions(harness: h.Harness, keep: fn(types.Input) -> Bool) -> List(Int) {
  h.transcript(harness)
  |> list.filter_map(fn(entry) {
    case entry.source, keep(entry.input) {
      Some(source), True -> Ok(source.seq)
      _, _ -> Error(Nil)
    }
  })
}

fn is_turn_prompt(input: types.Input) -> Bool {
  case input {
    types.User(text) -> string.starts_with(text, "turn ")
    _ -> False
  }
}

fn nth(items: List(Int), pick: Int) -> Int {
  let assert Ok(item) =
    list.drop(items, pick % list.length(items)) |> list.first
  item
}

fn write(harness: h.Harness, name: String, text: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(harness.workspace <> "/" <> name, <<text:utf8>>)
  Nil
}
