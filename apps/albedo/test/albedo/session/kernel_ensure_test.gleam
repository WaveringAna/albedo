//// A session with no attached kernel gets one when work outside a turn asks
//// for it, so another extension can hand it an event frame after a restart or
//// an idle release; a session that is ending starts nothing.
////
//// Defects: the `kernel_events` post answering "no attached kernel" instead of
//// booting one, which made the MCP Events filter pause as lost whenever the
//// session rested; booting a second kernel over a live one; a closed session
//// starting one at all. The real runtime boot, session actor and kernel run
//// here; only the provider is scripted (`support/turn_harness`).

import albedo/kernel as python
import albedo/runtime
import albedo/runtime/services/events as kernel_events
import albedo/session
import albedo/support/turn_harness as h
import gleam/json
import gleam/list
import gleam/result

fn held(harness: h.Harness, session: String) -> Result(runtime.Session, Nil) {
  list.key_find(runtime.held_kernels(harness.host), session)
}

/// The frame the capability posts, as a kernel's outbox takes it.
fn frame() -> json.Json {
  json.object([
    #("id", json.string("sub-1")),
    #("nonce", json.string("n-1")),
    #("events", json.array([], json.object)),
  ])
}

fn post(harness: h.Harness) -> Result(Nil, String) {
  kernel_events.capability().post(harness.id, "mcp_event_batch", frame())
}

/// A session that rested and lost its kernel gets one from the post, which
/// then reaches that kernel instead of failing, so its filter can run.
pub fn an_event_post_boots_a_kernel_a_resting_session_lacks_test() -> Nil {
  let harness = h.start([], [])
  assert held(harness, harness.id) == Error(Nil)
  assert post(harness) == Ok(Nil)
  let assert Ok(session) = held(harness, harness.id)
  // The frame went to the kernel this post booted, not to a second one.
  assert python.alive(session.kernel)
  h.stop(harness)
}

/// A live kernel takes the frame as it is: the post boots no second one.
pub fn an_event_post_keeps_the_live_kernel_it_finds_test() -> Nil {
  let harness = h.start([h.python("c1", "value = 1"), h.text("done")], [])
  let _ = h.say(harness, "boot a kernel")
  h.idle(harness, 30_000)
  let assert Ok(live) = held(harness, harness.id)
  assert post(harness) == Ok(Nil)
  let assert Ok(after) = held(harness, harness.id)
  assert after.kernel == live.kernel
  h.stop(harness)
}

/// A session that ended starts no kernel for the frame.
pub fn an_event_post_to_an_ended_session_starts_no_kernel_test() -> Nil {
  let harness = h.start([], [])
  session.close(harness.session)
  assert result.is_error(post(harness))
  assert held(harness, harness.id) == Error(Nil)
  runtime.stop(harness.host)
}

/// The capability answers a session this daemon does not know with an error,
/// and starts nothing.
pub fn an_event_post_to_an_unknown_session_is_an_error_test() -> Nil {
  let harness = h.start([], [])
  assert result.is_error(kernel_events.capability().post(
    "no-such-session",
    "mcp_event_batch",
    frame(),
  ))
  assert held(harness, "no-such-session") == Error(Nil)
  h.stop(harness)
}
