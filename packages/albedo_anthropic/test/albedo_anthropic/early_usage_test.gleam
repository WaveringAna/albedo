//// Anthropic counts the input before it writes, and says so as the message
//// starts. The proxy passes that on, and a call that fails midway is recorded
//// with it, so it must be heard ahead of everything else.

import albedo_anthropic/stream
import albedo_model as types
import albedo_model/cost
import gleam/option.{None, Some}

pub fn the_input_is_metered_before_the_message_starts_test() -> Nil {
  let assert Ok(#(_, events, None)) =
    stream.reducer("claude-fixture", [], cost.none).feed(
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":12,\"output_tokens\":1,\"cache_read_input_tokens\":200,\"cache_creation_input_tokens\":14}}}",
    )
  assert events
    == [
      types.Metered(
        types.Usage(226, 1, Some(200), Some(14), None, None, None),
        None,
      ),
      types.Started("msg_1"),
    ]
}

/// A client that asked for an alias learns which model answered it.
pub fn the_start_names_the_model_that_answers_test() -> Nil {
  let assert Ok(#(
    _,
    [
      types.Served(Some("claude-fixture-20270101"), None),
      types.Started("msg_1"),
    ],
    None,
  )) =
    stream.reducer("claude-fixture", [], cost.none).feed(
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-fixture-20270101\"}}",
    )
  Nil
}

pub fn a_start_without_usage_meters_nothing_test() -> Nil {
  let assert Ok(#(_, [types.Started("msg_1")], None)) =
    stream.reducer("claude-fixture", [], cost.none).feed(
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}",
    )
  Nil
}
