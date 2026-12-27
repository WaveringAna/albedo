//// A retry is visible only during the provider backoff of a live turn.

import albedo/agent/model_loop/model_request
import albedo/observation/events as view
import albedo/platform/bus/bus
import albedo/records/history/conversation
import albedo/runtime
import albedo/session/session_state
import albedo/session/turns/session_progress
import albedo/support/scratch
import albedo/support/session_state_fixture
import albedo_clock
import albedo_model as types
import albedo_sdk/session_control
import albedo_sdk/session_info
import gleam/option.{None, Some}

fn with_session(id: String, check: fn(session_state.State(Nil)) -> Nil) -> Nil {
  let home = scratch.directory("albedo-retry-status-")
  let assert Ok(host) = runtime.start_with_extensions(home <> "/fixture.db", [])
  let assert Ok(_) = conversation.initialise(runtime.ledger(host))
  let info =
    session_info.Info(
      id,
      "fixture",
      home,
      "model",
      "profile",
      types.ChatCompletions,
      session_info.Idle,
      None,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  let state = session_state_fixture.state(home, host, info)
  bus.running(id, True)
  check(state)
  bus.running(id, False)
  runtime.stop(host)
  scratch.cleanup(home)
}

/// Publishing `view.Retry` records the attempt, error, and backoff timestamp
/// on the bus so parent snapshots can observe it.
pub fn retry_event_publishes_backoff_status_test() -> Nil {
  use state <- with_session("retry-publish")
  assert bus.turn_status(state.info.id) == #(True, None)
  let before = albedo_clock.system_ms()
  let _state =
    session_progress.publish_active(
      state,
      view.Retry("run", 3, "provider unavailable: 503", 16_000),
    )
  let assert #(
    True,
    Some(session_control.RetryStatus(attempt:, error:, retry_at_ms:)),
  ) = bus.turn_status(state.info.id)
  assert attempt == 3
  assert error == "provider unavailable: 503"
  assert retry_at_ms >= before + albedo_clock.delay_ms(16_000)
  bus.running(state.info.id, False)
  assert bus.turn_status(state.info.id) == #(False, None)
}

pub fn silent_attempt_does_not_extend_backoff_test() -> Nil {
  use state <- with_session("retry-expiry")
  let _state =
    session_progress.publish_active(
      state,
      view.Retry("run", 2, model_request.speechless_retry, 0),
    )
  assert bus.turn_status(state.info.id) == #(True, None)
  let expired =
    session_control.RetryStatus(
      3,
      "unavailable",
      albedo_clock.system_ms() + 1000,
    )
  bus.retrying(state.info.id, expired, albedo_clock.monotonic_ms() - 1)
  assert bus.turn_status(state.info.id) == #(True, None)
}

pub fn retry_reason_keeps_provider_details_out_of_history_test() -> Nil {
  assert model_request.retry_reason(types.Timeout(types.AwaitingFirstEvent, 100))
    == "provider went silent after accepting the request"
  assert model_request.retry_reason(types.Timeout(types.Connecting, 100))
    == "provider request timed out connecting"
  assert model_request.retry_reason(types.UnexpectedEnd)
    == "unexpected end of provider stream"
  assert model_request.retry_reason(types.Refused(
      types.Unavailable,
      Some(503),
      "private response",
    ))
    == "provider unavailable: 503"
  assert model_request.retry_reason(types.ConnectionError("private URL"))
    == "provider connection error"
}
