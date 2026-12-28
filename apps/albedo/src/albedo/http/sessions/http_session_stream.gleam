//// Session follow batches for the `/events` socket: replay cursors, durable
//// resets, and delivery acknowledgement.

import albedo/http/sessions/http_session_resource
import albedo/observation/events
import albedo/platform/refusal
import albedo/runtime
import albedo/session
import albedo_protect
import albedo_sdk/http_api as sdk_http_api
import albedo_wire/unreferenced as stream
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn session_batch(
  secret: String,
  host: runtime.Runtime,
  page: session.Page,
  after: Option(session.Cursor),
  tail: Int,
) -> Result(String, sdk_http_api.Failure) {
  let batch = case page.snapshot {
    None ->
      // Replay events are already encoded once for every subscriber.
      Ok(
        stream.encode_replay_batch(stream.ReplayBatch(
          generation: page.cursor.generation,
          cursor: page.cursor.sequence,
          events: page.events,
        )),
      )
    Some(capture) -> {
      use snapshot <- result.try(http_session_resource.snapshot(
        secret,
        host,
        capture,
        tail,
      ))
      let reason = case after {
        None -> stream.ResetEventDataReasonInitial
        Some(cursor) if cursor.generation != page.cursor.generation ->
          stream.ResetEventDataReasonGenerationChanged
        _ -> stream.ResetEventDataReasonReplayUnavailable
      }
      // session.read captures the reset at its cursor, with no replay tail.
      let reset = stream.ResetEvent(stream.ResetEventData(reason))
      Ok(
        stream.encode_reset_batch(stream.ResetBatch(
          generation: page.cursor.generation,
          cursor: page.cursor.sequence,
          events: #(reset, []),
          snapshot:,
        )),
      )
    }
  }
  use batch <- result.try(result.map(batch, json.to_string))
  case string.code_unit_size(batch) <= sdk_http_api.response_limit - 1024 {
    True -> Ok(batch)
    False -> Error(refusal.failure(refusal.SnapshotTooLarge))
  }
}

/// Read a replay batch; a stopped session has no next batch.
pub fn read_batch(
  secret: String,
  host: runtime.Runtime,
  worker: session.Session,
  after: Option(session.Cursor),
  tail: Int,
) -> Result(Option(#(session.Page, String)), sdk_http_api.Failure) {
  case albedo_protect.attempt(fn() { session.read(worker, after) }) {
    Error(_) | Ok(Ok(None)) -> Ok(None)
    Ok(Error(problem)) -> Error(refusal.failure(problem))
    Ok(Ok(Some(page))) -> {
      use batch <- result.try(session_batch(secret, host, page, after, tail))
      Ok(Some(#(page, batch)))
    }
  }
}

pub fn watch(worker: session.Session, key: String, notify: fn() -> Nil) -> Nil {
  session.watch(worker, process.self(), key, notify)
}

pub fn acknowledge(
  worker: session.Session,
  key: String,
  cursor: session.Cursor,
  wake: Bool,
) -> Nil {
  session.consumed(worker, process.self(), key, cursor, wake)
}

pub fn close(worker: session.Session, key: String) -> Nil {
  session.unwatch(worker, process.self(), key)
}

pub fn failure_batch(
  cursor: session.Cursor,
  failure: sdk_http_api.Failure,
) -> String {
  stream.encode_failure_batch(
    stream.FailureBatch(
      generation: cursor.generation,
      cursor: cursor.sequence,
      events: [stream.FailureEvent(events.reason(failure.code, failure.detail))],
    ),
  )
  |> json.to_string
}

pub fn cursor(
  generation: Option(String),
  sequence: Option(Int),
) -> Result(Option(session.Cursor), sdk_http_api.Failure) {
  case generation, sequence {
    _, Some(n) if n < 0 || n > 9_007_199_254_740_991 ->
      Error(sdk_http_api.invalid("after_seq is outside its allowed range"))
    None, _ -> Ok(None)
    Some(generation), Some(sequence) -> {
      use _ <- result.try(
        case
          string.code_unit_size(generation) == 22
          && list.all(string.to_graphemes(generation), fn(character) {
            string.contains(
              "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
              character,
            )
          })
        {
          True -> Ok(Nil)
          False -> Error(sdk_http_api.invalid("invalid replay generation"))
        },
      )
      Ok(Some(session.Cursor(generation, sequence)))
    }
    Some(_), None ->
      Error(sdk_http_api.invalid("after_generation requires after_seq"))
  }
}
