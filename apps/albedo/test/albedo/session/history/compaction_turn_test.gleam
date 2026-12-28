//// Manual compaction with the rolling strategy, on a session with a real
//// store, runtime, and model loop.
////
//// Defects: compaction that rewrites or drops durable transcript rows; a
//// next turn that does not read the summary; a projected prefix that
//// changes from one turn to the next after compaction, which defeats the
//// provider's prompt cache. The provider is scripted.

import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/session
import albedo/session/history/session_namespace
import albedo/support/turn_harness as h
import albedo_ext_lcm
import albedo_ext_rolling
import albedo_model as types
import albedo_wire/sessions as wire
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn turn_requests(harness: h.Harness) -> List(types.Request) {
  h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
}

fn turn(harness: h.Harness, prompt: String) -> types.Request {
  let _ = h.say(harness, prompt)
  h.idle(harness, 20_000)
  let assert Ok(last) = list.last(turn_requests(harness))
  last
}

pub fn compaction_keeps_the_transcript_and_later_turns_share_a_prefix_test() -> Nil {
  let harness =
    h.start(list.repeat(h.text("older conversation summary"), 12), [
      albedo_ext_rolling.extension(),
    ])
  list.each(["first turn", "second turn", "third turn", "fourth turn"], fn(p) {
    let _ = turn(harness, p)
    Nil
  })
  let before = h.transcript(harness)
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  assert report.effective_strategy == Some("rolling")
  assert !report.selection_applied
  let assert Some(observation) = report.observation
  assert observation.evicted > 0
  assert string.contains(observation.summary, "older conversation summary")
  // Durable rows stay as they were; compaction only adds.
  assert list.take(h.transcript(harness), list.length(before)) == before
  let fifth = turn(harness, "fifth turn")
  assert string.contains(
    string.inspect(fifth.input),
    "[older conversation summary;",
  )
  let sixth = turn(harness, "sixth turn")
  assert list.take(sixth.input, list.length(fifth.input)) == fifth.input
  h.stop(harness)
}

fn choose_coding_lcm(harness: h.Harness) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let changed =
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
        selection: config.SelectionPatch(
          Some(Some(dict.from_list([#("coding-lcm", Some(True))]))),
          None,
          None,
          None,
        ),
        catalog_revision: None,
        prompts: None,
        assistant_name: None,
        live_output: None,
      ),
      None,
    )
  let assert Ok(_) = changed
  Nil
}

fn kernel(harness: h.Harness) -> session_namespace.KernelObservation {
  let assert Ok(read) = session.status_read(harness.session)
  read.kernel
}

fn lcm_harness(first: List(h.Reply)) -> h.Harness {
  h.start_with_optional(
    list.append(first, list.repeat(h.text("older conversation summary"), 12)),
    [
      albedo_ext_rolling.extension(),
      albedo_ext_lcm.memory_extension(),
      albedo_ext_lcm.extension(),
    ],
    ["coding-lcm"],
  )
}

/// Saving a strategy is separate from applying it: compaction naming the
/// saved strategy applies it, and keeps the kernel that already runs.
pub fn compaction_applies_the_saved_strategy_and_keeps_the_kernel_test() -> Nil {
  let harness = lcm_harness([h.text("hello"), h.python("c1", "kept = 1")])
  let _ = turn(harness, "first turn")
  let _ = turn(harness, "open the kernel")
  let assert Some(before) = kernel(harness).instance_id
  choose_coding_lcm(harness)
  let assert Ok(report) =
    session.compact_session(harness.session, Some("coding-lcm"))
  assert report.selection_applied
  assert report.effective_strategy == Some("coding-lcm")
  assert report.state == wire.CompactionResultStateCompacted
  assert kernel(harness).instance_id == Some(before)
  h.stop(harness)
}

/// A session that never ran a cell compacts without opening a kernel.
pub fn compacting_a_session_without_cells_opens_no_kernel_test() -> Nil {
  let harness = lcm_harness([])
  let _ = turn(harness, "first turn")
  let _ = turn(harness, "second turn")
  choose_coding_lcm(harness)
  let assert Ok(report) =
    session.compact_session(harness.session, Some("coding-lcm"))
  assert report.state == wire.CompactionResultStateCompacted
  assert kernel(harness).instance_id == None
  h.stop(harness)
}
