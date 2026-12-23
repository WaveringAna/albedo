import albedo_model as types
import albedo_model/thread
import gleam/option.{None, Some}

fn silent(_thread: types.Thread) -> Nil {
  Nil
}

pub fn a_continuation_sends_what_follows_the_last_assistant_test() -> Nil {
  let mode = Some(types.ContinueThread("previous"))
  let items = ["second", "first", "assistant", "opening"]
  assert thread.select(mode, items, fn(item) { item == "assistant" })
    == #(mode, ["first", "second"])
}

pub fn continuation_without_an_assistant_creates_with_the_full_history_test() -> Nil {
  let mode = Some(types.ContinueThread("previous"))
  assert thread.select(mode, ["latest", "first"], fn(_) { False })
    == #(Some(types.StartThread), ["first", "latest"])
}

pub fn a_refused_create_does_not_repeat_if_requested_mode_was_continue_test() -> Nil {
  let mode = Some(types.ContinueThread("previous"))
  let assert Error(types.InvalidRequest("plain request refused")) =
    thread.exchange(mode, silent, fn(mode) {
      case mode {
        Some(types.ContinueThread(_)) -> Ok(#(Some(types.StartThread), None))
        Some(types.StartThread) ->
          Error(types.InvalidRequest("unexpected second create"))
        None -> Error(types.InvalidRequest("plain request refused"))
      }
    })
  Nil
}

pub fn only_a_reply_to_a_threaded_request_names_a_thread_test() -> Nil {
  let answered =
    types.Turn(Some("reply"), [], [], None, types.Complete, None, [], None)
  let mode = Some(types.StartThread)
  let assert Ok(turn) =
    thread.exchange(mode, silent, fn(mode) {
      case mode {
        Some(_) -> Ok(#(mode, None))
        None -> Ok(#(None, Some(answered)))
      }
    })
  assert turn == answered
  let assert Ok(turn) =
    thread.exchange(mode, silent, fn(mode) { Ok(#(mode, Some(answered))) })
  assert turn.thread == Some("reply")
}
