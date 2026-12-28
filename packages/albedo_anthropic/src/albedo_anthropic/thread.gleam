//// Optional server-side Messages state. The caller still owns the full history.

import albedo_anthropic/generated/protocol as api
import albedo_env/log
import albedo_model as types
import albedo_model/thread
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn betas(thread: Option(types.Thread)) -> List(String) {
  case thread {
    None -> []
    Some(_) -> ["message-threads-2026-08-12"]
  }
}

pub fn fields(thread: Option(types.Thread)) -> List(#(String, Json)) {
  case control(thread) {
    None -> []
    Some(value) -> [#("thread", api.encode_thread(value))]
  }
}

pub fn control(thread: Option(types.Thread)) -> Option(api.Thread) {
  case thread {
    None -> None
    Some(types.StartThread) -> Some(api.Thread("create", None))
    Some(types.ContinueThread(previous)) ->
      Some(api.Thread("continue", Some(previous)))
  }
}

/// A thread request can be recovered before any events, unlike a plain one.
pub fn recovery(mode: Option(types.Thread)) -> Option(fn(Int, String) -> Bool) {
  option.map(mode, fn(_) { recoverable })
}

/// `thread.exchange` for a wire that sends message threads.
pub fn exchange(
  mode: Option(types.Thread),
  send: fn(Option(types.Thread)) ->
    Result(#(Option(types.Thread), Option(types.Turn)), types.Error),
) -> Result(types.Turn, types.Error) {
  thread.exchange(mode, refused, send)
}

fn refused(thread: types.Thread) -> Nil {
  log.debug(case thread {
    types.ContinueThread(_) ->
      "Anthropic refused a message thread continuation; replaying full history"
    types.StartThread ->
      "Anthropic refused to create a message thread; replaying without a thread"
  })
}

fn recoverable(_status: Int, body: String) -> Bool {
  json.parse(body, api.thread_error_decoder())
  |> result.map(fn(value) {
    string.starts_with(value.error.details.error_code, "thread_")
  })
  |> result.unwrap(False)
}
