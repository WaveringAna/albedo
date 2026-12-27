//// The estimate counts an encoded schema as text and rounds the bytes of a
//// tool call id and its output together, as for a single user message.

import albedo_model as types
import albedo_model/size
import albedo_property
import gleam/json
import qcheck

pub fn tool_bytes_cost_the_same_as_their_flattened_text_test() -> Nil {
  let route = size.Route("test", "tool-bytes", size.by_bytes)
  use #(id, output) <- albedo_property.run(
    100,
    qcheck.tuple2(qcheck.string(), qcheck.string()),
  )
  let schema = json.object([#("title", json.string("é\n" <> output))])
  let tool = types.Tool("", "", schema, False)
  let result = types.ToolOutput(id, output, [])
  assert size.estimate_request(route, "", [tool], [result])
    == size.estimate_request(route, json.to_string(schema), [], [
      types.User(id <> output),
    ])
}
