import albedo_sdk/session_info

// A session's spend is the total of its request rows, per statement, and it
// belongs to the session rather than to a call or to a model: it must survive
// an extension reload, and it must count the calls that no turn committed (a
// summarizer, a cache-warming ping, a retried attempt). The E2E provider
// reports one figure for one model, so the rest is here.
import albedo/history/conversation
import albedo/observation/stream_trace
import albedo/runtime
import albedo/storage/requests
import albedo/support/scratch
import albedo/usage/usage
import albedo_model as types
import albedo_sdk/request_history
import gleam/option.{type Option, None, Some}
import gleeunit/should

fn session() -> conversation.Info {
  session_info.Info(
    "s",
    "new session",
    "/tmp",
    "claude",
    "opus",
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
}

fn call(
  kind: requests.Kind,
  model: String,
  figures: Option(types.Cost),
) -> requests.Call {
  requests.Call(
    "s",
    kind,
    "profile",
    "provider",
    None,
    model,
    None,
    0,
    1,
    requests.Completed,
    None,
    request_history.Prefix("head", 1, Some(0), None, None),
    [],
    "run",
    "",
    stream_trace.Streamed(None, 0, 0, 0),
    stream_trace.Reported(None, None, None, None, None, None, figures),
    None,
    None,
    None,
  )
}

fn charged(usd: Float) -> Option(types.Cost) {
  Some(types.Cost(charged_usd: Some(usd), counted_usd: None, listed_usd: None))
}

fn counted(usd: Float) -> Option(types.Cost) {
  Some(types.Cost(charged_usd: None, counted_usd: Some(usd), listed_usd: None))
}

fn spent(
  charged_usd: Option(Float),
  counted_usd: Option(Float),
) -> Result(Option(types.Cost), String) {
  Ok(
    Some(types.Cost(
      charged_usd: charged_usd,
      counted_usd: counted_usd,
      listed_usd: None,
    )),
  )
}

/// Every row adds its figures to its own statement, whichever model served it
/// and whether or not a turn committed it, and a call that names no figure adds
/// nothing. A reload clears the measurement of the last call and keeps the
/// total.
pub fn a_sessions_spend_counts_every_call_and_survives_a_reload_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session())
  let record = fn(kind, model, figures) {
    let assert Ok(_) = requests.record(ledger, call(kind, model, figures))
    Nil
  }
  record(requests.Turn, "claude-haiku-5.5", counted(0.5))
  // Another model adds to the same total.
  record(requests.Turn, "deepseek-v4.1-flash", charged(0.25))
  // A summarizer call, and a retried attempt, cost money that no turn recorded.
  record(requests.Summarizer, "claude-haiku-5.5", charged(0.125))
  record(requests.Background, "claude-haiku-5.5", None)
  conversation.load_spend(ledger, "s")
  |> should.equal(spent(Some(0.375), Some(0.5)))

  // A reload clears the measurement of the last call, because the prompt that
  // it describes changed. The total stays, so a client that reconnects still
  // shows the cost of the session without a call to ask.
  let metadata = usage.Metadata("opus", 1, None, None, None, None, None)
  let assert Ok(_) = conversation.record_usage(ledger, "s", metadata)
  conversation.load_usage(ledger, "s") |> should.equal(Ok(Some(metadata)))
  let assert Ok(_) = conversation.clear_usage(ledger, "s")
  conversation.load_usage(ledger, "s") |> should.equal(Ok(None))
  conversation.load_spend(ledger, "s")
  |> should.equal(spent(Some(0.375), Some(0.5)))

  record(requests.Turn, "opus", charged(0.5))
  conversation.load_spend(ledger, "s")
  |> should.equal(spent(Some(0.875), Some(0.5)))
  runtime.stop(host)
  scratch.remove_database(path)
}
