//// Turn stream failures and backoff decisions are different populations.
//// Neither metric consults an HTTP status, message or provider payload.

import albedo/agent/model_loop/model_request
import albedo/records/storage/requests
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model as types
import gleam/bool
import gleam/option.{type Option, None, Some}

/// Only numbered retries (including resumptions) that passed publication,
/// restart and cache checks. A new request with a fresh budget starts at one.
pub fn start_attempt(
  kind: requests.Kind,
  protocol: types.Protocol,
  attempt: Int,
) -> Option(metrics.Attempt) {
  use <- bool.guard(kind != requests.Turn, None)
  case attempt > 1 {
    True -> metrics.count(metric.RetryStarted)
    False -> Nil
  }
  metrics.start(protocol)
}

/// Settle the result claimed after the restart gate. Dropped attempts have
/// no terminal observations, including failure counts.
pub fn finish_attempt(
  observation: Option(metrics.Attempt),
  outcome: Result(types.Turn, types.Error),
) -> Nil {
  metrics.finish(observation, outcome)
  case observation, outcome {
    Some(attempt), Error(error) -> failure(metrics.protocol(attempt), error)
    _, _ -> Nil
  }
}

/// Cancellations already have their own outcome and are not failures.
fn failure(protocol: types.Protocol, error: types.Error) -> Nil {
  case error {
    types.Cancelled -> Nil
    types.Timeout(..) -> metrics.count(metric.AttemptTimeout(protocol))
    types.ConnectionError(_) | types.UnexpectedEnd ->
      metrics.count(metric.AttemptNetwork(protocol))
    types.InvalidRequest(_)
    | types.InvalidEvent(_)
    | types.EventTooLarge
    | types.Unsupported(_) -> metrics.count(metric.AttemptInvalid(protocol))
    types.Looped -> metrics.count(metric.AttemptOther(protocol))
    types.Refused(reason, ..) -> metrics.count(refusal(protocol, reason))
  }
}

fn refusal(protocol: types.Protocol, reason: types.Refusal) -> metric.Counter {
  case reason {
    types.RateLimited(_) | types.AccountBlocked(types.OutOfCredit) ->
      metric.AttemptRateLimit(protocol)
    types.CredentialRejected | types.AccountBlocked(_) ->
      metric.AttemptAuth(protocol)
    types.Unavailable | types.Failed -> metric.AttemptServer(protocol)
    types.ContextTooLong | types.ReplayRejected ->
      metric.AttemptInvalid(protocol)
    types.ModelUnavailable | types.ContentRefused(_) | types.Rejected ->
      metric.AttemptOther(protocol)
  }
}

/// The retry policy and publication gate already allowed this wait. The
/// attempt might still be stopped before it reaches the provider.
pub fn backoff(
  error: types.Error,
  wait_for_stop: fn() -> Result(Nil, Nil),
) -> Nil {
  count_retry(error)
  case metrics.time(metric.RetryBackoff, wait_for_stop) {
    Ok(Nil) -> metrics.count(metric.RetryInterrupted)
    Error(Nil) -> Nil
  }
}

fn count_retry(error: types.Error) -> Nil {
  case error {
    types.ConnectionError(_) -> metrics.count(metric.RetryConnection)
    types.Timeout(..) ->
      metrics.count(case model_request.accepted_timeout(error) {
        True -> metric.RetryAcceptedTimeout
        False -> metric.RetryTimeout
      })
    types.UnexpectedEnd -> metrics.count(metric.RetryUnexpectedEnd)
    types.Looped -> metrics.count(metric.RetryLooped)
    types.Refused(types.Unavailable, ..) ->
      metrics.count(metric.RetryUnavailable)
    _ -> Nil
  }
}
