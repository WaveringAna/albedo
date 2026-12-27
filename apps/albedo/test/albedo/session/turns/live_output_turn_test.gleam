//// A session's live output choice through its configuration, on the
//// in-process harness: a change is saved and read back, a running session
//// follows it without a restart, and a reply under `off` sends no text to
//// watchers yet commits as usual.

import albedo/platform/settings/live_output
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn configuration(harness: h.Harness) -> config.Configuration {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  captured.configuration
}

fn choose(harness: h.Harness, mode: Option(live_output.Mode)) -> Nil {
  let current = configuration(harness)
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
        prompts: None,
        assistant_name: None,
        live_output: Some(mode),
      ),
      None,
    )
  Nil
}

/// The types of the events a turn answering `reply` published.
fn turn_events(harness: h.Harness, reply: String) -> List(String) {
  let assert Ok(Some(session.Page(cursor, _, _))) =
    session.read(harness.session, None)
  h.push(harness, [h.text(reply)])
  let _ = h.say(harness, "answer")
  h.idle(harness, 30_000)
  let assert Ok(Some(session.Page(_, events, None))) =
    session.read(harness.session, Some(cursor))
  list.filter_map(events, fn(event) {
    json.parse(
      json.to_string(event),
      decode.field("type", decode.string, decode.success),
    )
  })
}

pub fn off_commits_a_reply_it_did_not_stream_test() -> Nil {
  let harness = h.start([], [])
  choose(harness, Some(live_output.Off))
  assert configuration(harness).live_output == Some(live_output.Off)
  let types = turn_events(harness, "quietly done")
  assert !list.contains(types, "text")
  assert list.contains(types, "message")
  assert list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "quietly done")
  })

  // Following the default again streams the next reply.
  live_output.saved_default(harness.home, live_output.Stream)
  choose(harness, None)
  assert configuration(harness).live_output == None
  assert list.contains(turn_events(harness, "loudly done"), "text")
  h.stop(harness)
}
