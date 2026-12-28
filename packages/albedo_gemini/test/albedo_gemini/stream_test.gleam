import albedo_gemini/stream
import albedo_model as types
import gleam/option.{None}

// Later candidates must be well formed even though only the first one
// contributes text, calls and a finish reason.
pub fn only_the_first_of_multiple_valid_candidates_is_published_test() -> Nil {
  let first =
    "{\"content\":{\"parts\":[{\"text\":\"first\"}]},\"finishReason\":\"STOP\",\"finishMessage\":null}"
  let second =
    "{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"run\"}}]},\"finishReason\":\"SAFETY\"}"
  let frame = fn(other) { "{\"candidates\":[" <> first <> "," <> other <> "]}" }
  let assert Ok(#(next, [types.TextDelta(0, 0, "first")], None)) =
    stream.reducer().feed(frame(second))
  let assert Ok(turn) = next.finish()
  assert turn.finish == types.Complete
  assert turn.tool_calls == []
  let assert Error(types.InvalidEvent(_)) = stream.reducer().feed(frame("null"))
  Nil
}

pub fn an_error_takes_precedence_over_malformed_candidates_test() -> Nil {
  let frame =
    "{\"candidates\":false,\"error\":{\"code\":503,\"status\":\"UNAVAILABLE\",\"message\":\"busy\"}}"
  let assert Error(types.Refused(types.Unavailable, None, "busy")) =
    stream.reducer().feed(frame)
  Nil
}
