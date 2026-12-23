import albedo_model as types
import albedo_model/replay
import gleam/json
import gleam/option.{None}

/// The transcript stores a replay item's value without its JSON, so a turn
/// loaded again must spell the item as the turn that received it did.
pub fn a_reloaded_item_keeps_its_bytes_test() -> Nil {
  let assert Ok(item) =
    types.replay_from_json(
      types.ChatCompletions,
      replay.message(json.string("on it"), "thinking", None, [
        types.ToolCall("call_1", "python", "{}"),
      ]),
    )
  let reloaded =
    types.replay_item(types.replay_protocol(item), types.replay_value(item))
  assert json.to_string(types.replay_json(reloaded))
    == json.to_string(types.replay_json(item))
}
