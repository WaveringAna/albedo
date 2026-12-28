import albedo_model as types
import albedo_model/replay
import gleam/string

pub fn call(id: String) -> types.Input {
  let call = replay.function_call(types.ToolCall(id, "python", "{}"))
  let assert Ok(item) = types.replay_from_json(types.Responses, call)
  types.Replay(item)
}

pub fn step(id: String, width: Int) -> List(types.Input) {
  [call(id), types.ToolOutput(id, string.repeat("x", width), [])]
}
