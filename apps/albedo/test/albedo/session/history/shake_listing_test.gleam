import albedo/session/routing/session_shake
import albedo/session/session_state
import albedo/support/session_state_fixture
import albedo/support/turn_harness
import albedo_model as types
import albedo_sdk/session_info
import gleam/option.{None}

pub fn a_listing_without_clips_leaves_the_history_unread_test() -> Nil {
  let harness = turn_harness.start([], [])
  let assert #(state, Ok(_)) = session_shake.shake(session(harness), [])
  assert state.history == None
  turn_harness.stop(harness)
}

fn session(harness: turn_harness.Harness) -> session_state.State(Nil) {
  let info =
    session_info.Info(
      harness.id,
      "harness session",
      harness.workspace,
      "scripted",
      "scripted-model",
      types.Responses,
      session_info.Idle,
      None,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  session_state.State(
    ..session_state_fixture.state(harness.home, harness.host, info),
    history: None,
  )
}
