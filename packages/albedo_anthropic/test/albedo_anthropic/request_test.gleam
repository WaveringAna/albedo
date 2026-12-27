import albedo_anthropic/request
import albedo_model as types
import albedo_property
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import qcheck

pub fn a_retry_replays_history_without_the_refused_thread_id_test() -> Nil {
  use turns <- albedo_property.run(30, qcheck.bounded_int(1, 12))
  let history =
    list.repeat([types.User("ask"), types.Assistant("reply")], turns)
    |> list.flatten
  let input = list.append(history, [types.User("again")])
  let original = Some(types.ContinueThread("msg_1"))
  let call =
    types.Request(
      "model",
      None,
      input,
      [],
      Some(100),
      types.Options(..types.defaults, thread: original),
    )
  let encode = fn(mode) {
    let assert Ok(#(sent, fields)) = case mode == original {
      True -> request.threaded_fields(call, None, None, request.inline)
      False -> request.attempt_fields(call, None, None, request.inline, mode)
    }
    assert sent == mode
    let assert Ok(messages) = list.key_find(fields, "messages")
    let assert Ok(items) =
      json.parse(json.to_string(messages), decode.list(decode.dynamic))
    #(list.length(items), list.key_find(fields, "thread"))
  }
  let assert #(1, Ok(continued)) = encode(original)
  assert json.parse(
      json.to_string(continued),
      decode.at(["previous_message_id"], decode.string),
    )
    == Ok("msg_1")
  let assert #(count, Ok(created)) = encode(Some(types.StartThread))
  assert count == list.length(input)
  assert json.parse(
      json.to_string(created),
      decode.dict(decode.string, decode.string),
    )
    == Ok(dict.from_list([#("type", "create")]))
  assert encode(None) == #(list.length(input), Error(Nil))
}
