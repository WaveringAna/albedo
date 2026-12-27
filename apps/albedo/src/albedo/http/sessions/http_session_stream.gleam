//// Session follow batches for the `/events` socket: replay cursors, durable
//// resets, and delivery acknowledgement.

import albedo/http/sessions/http_session_resource
import albedo/platform/refusal
import albedo/runtime
import albedo/session
import albedo_protect
import albedo_sdk/http_api as sdk_http_api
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
  let events = page.events
  let fields = [
    #("generation", json.string(page.cursor.generation)),
    #("cursor", json.int(page.cursor.sequence)),
  ]
  let batch = case page.snapshot {
    None ->
      Ok(
        json.object([
          #("events", json.array(events, fn(value) { value })),
          ..fields
        ]),
      )
    Some(capture) -> {
      use snapshot <- result.try(http_session_resource.encode(
        secret,
        host,
        capture,
        tail,
      ))
      let reason = case after {
        None -> "initial"
        Some(cursor) if cursor.generation != page.cursor.generation ->
          "generation_changed"
        _ -> "replay_unavailable"
      }
      let reset =
        json.object([
          #("type", json.string("reset")),
          #("data", json.object([#("reason", json.string(reason))])),
        ])
      Ok(
        json.object([
          #("snapshot", snapshot),
          #("events", json.array([reset, ..events], fn(value) { value })),
          ..fields
        ]),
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
  json.object([
    #("generation", json.string(cursor.generation)),
    #("cursor", json.int(cursor.sequence)),
    #(
      "events",
      json.array(
        [
          json.object([
            #("type", json.string("failure")),
            #("data", sdk_http_api.reason(failure.code, failure.detail)),
          ]),
        ],
        fn(value) { value },
      ),
    ),
  ])
  |> json.to_string
}

pub fn cursor(
  parameters: List(#(String, String)),
) -> Result(Option(session.Cursor), sdk_http_api.Failure) {
  case
    list.key_find(parameters, "after_generation"),
    list.key_find(parameters, "after_seq")
  {
    Error(_), Error(_) -> Ok(None)
    Ok(generation), Ok(_) -> {
      use sequence <- result.try(sdk_http_api.integer_parameter(
        parameters,
        "after_seq",
        0,
        9_007_199_254_740_991,
      ))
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
    Error(_), Ok(_) -> {
      use _ <- result.try(sdk_http_api.integer_parameter(
        parameters,
        "after_seq",
        0,
        9_007_199_254_740_991,
      ))
      Ok(None)
    }
    Ok(_), Error(_) ->
      Error(sdk_http_api.invalid("after_generation requires after_seq"))
  }
}
