//// Messages content blocks. Messages refuses an empty text block, so no block
//// here is one: `text` gives none for empty text, and `recorded` drops the
//// empty text blocks a stream recorded.

import albedo_anthropic/generated/protocol as api
import albedo_model.{type Input, Assistant, Replay, ToolOutput, User, UserImage} as types
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, Some}

pub opaque type Block {
  Block(fields: List(#(String, Json)))
  /// A block a Messages stream recorded, sent back exactly as it was read.
  Recorded(value: Json)
}

/// A text block, or none for empty text.
pub fn text(text: String) -> List(Block) {
  case text {
    "" -> []
    _ -> [Block(api.encode_text_fields(api.TextFields(text, option.None)))]
  }
}

/// An image block read from `source`.
pub fn image(source: Json) -> Block {
  Block(api.encode_image_fields(api.ImageFields(source, option.None)))
}

/// A tool call, its `input` an object.
pub fn tool_use(id: String, name: String, input: Json) -> Block {
  Block(
    api.encode_tool_use_fields(api.ToolUseFields(id, name, input, option.None)),
  )
}

/// The result of tool call `id`, made of `content`. Without any it is the
/// empty string, which Messages takes where it refuses an empty text block.
pub fn tool_result(id: String, content: List(Block)) -> Block {
  result_with(id, case content {
    [] -> json.string("")
    _ -> json.preprocessed_array(list.map(content, to_json))
  })
}

/// The result of tool call `id` as plain text, possibly empty.
pub fn text_result(id: String, text: String) -> Block {
  result_with(id, json.string(text))
}

fn result_with(id: String, content: Json) -> Block {
  Block(
    api.encode_tool_result_fields(api.ToolResultFields(id, content, option.None)),
  )
}

/// A block as a Messages stream recorded it, or none for an empty text
/// block, which a stream may record and a request may not carry.
pub fn recorded(value: Dynamic) -> List(Block) {
  case decode.run(value, api.recorded_block_decoder()) {
    Ok(api.RecordedBlock("text", text))
      if text == option.None || text == Some("")
    -> []
    _ -> [Recorded(types.encode_value(value))]
  }
}

/// `blocks` with `cache` set on the last, the end of the prefix it marks. A
/// recorded block is sent as it was read, so it takes no mark.
pub fn mark(
  blocks: List(Block),
  cache: Option(#(String, Json)),
) -> List(Block) {
  case cache, list.reverse(blocks) {
    Some(field), [Block(fields), ..earlier] ->
      list.reverse([Block(list.append(fields, [field])), ..earlier])
    _, _ -> blocks
  }
}

pub fn to_json(block: Block) -> Json {
  case block {
    Block(fields) -> json.object(fields)
    Recorded(value) -> value
  }
}

/// Whether a request that ends in `input` marks a cached prefix through it.
/// A replayed turn is history to read, not a prefix to write, and an input
/// that encodes no block has none to carry the mark. The encoders and their
/// `cache_marks` both ask this, so the marks a ledger records are the ones
/// sent.
pub fn marks_tail(input: Input) -> Bool {
  case input {
    Replay(_) -> False
    User(text) | Assistant(text) -> text != ""
    UserImage(text, images) -> text != "" || images != []
    ToolOutput(..) -> True
  }
}
