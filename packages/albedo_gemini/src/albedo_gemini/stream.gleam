//// Gemini `streamGenerateContent` SSE chunks reduced to albedo events and a plain
//// chat-shaped replay message: text, thinking text, and tool calls only.

import albedo_gemini/refusal
import albedo_json/decoding
import albedo_json/fields
import albedo_model as types
import albedo_model/replay
import albedo_model_stream.{type Reducer}
import gleam/bit_array
import gleam/crypto
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type Block {
  Thought(text: List(String))
  Text(text: List(String))
  Call(call: types.ToolCall)
}

type State {
  State(blocks: List(Block), usage: Option(types.Usage), finish: Option(Stop))
}

/// A candidate's `finishReason`, and the `finishMessage` that explains it.
type Stop {
  Stop(reason: String, message: Option(String))
}

type Chunk {
  Chunk(
    parts: List(Part),
    finish: Option(Stop),
    usage: Option(types.Usage),
    blocked: Option(String),
  )
}

type Part {
  Part(text: String, thought: Bool, call: Option(#(String, String, String)))
}

pub fn reducer() -> Reducer {
  albedo_model_stream.wrap(State([], None, None), step, finish)
}

fn step(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  use #(state, events) <- result.map(feed(state, data))
  #(state, events, None)
}

fn feed(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event)), types.Error) {
  use value <- result.try(
    json.parse(data, decode.dynamic)
    |> result.map_error(fn(error) {
      types.InvalidEvent("invalid Gemini JSON: " <> decoding.json_error(error))
    }),
  )
  case text_chunk(value) {
    Ok(chunk) -> apply(state, chunk)
    Error(Nil) -> decode_chunk(state, value)
  }
}

fn decode_chunk(
  state: State,
  value: dynamic.Dynamic,
) -> Result(#(State, List(types.Event)), types.Error) {
  use error <- result.try(
    decode.run(
      value,
      object({
        use error <- decode.optional_field(
          "error",
          None,
          present(
            object({
              use _ <- decode.optional_field("message", "", decode.string)
              use _ <- decode.optional_field("status", "", decode.string)
              decode.success(Nil)
            }),
          ),
        )
        decode.success(error)
      }),
    )
    |> result.replace_error(types.InvalidEvent("invalid Gemini stream error")),
  )
  case error {
    Some(_) -> Error(refusal.event(value, "unknown Gemini stream error"))
    None -> {
      use chunk <- result.try(
        decode.run(value, chunk_decoder())
        |> result.replace_error(types.InvalidEvent(
          "invalid Gemini stream chunk",
        )),
      )
      apply(state, chunk)
    }
  }
}

fn apply(
  state: State,
  chunk: Chunk,
) -> Result(#(State, List(types.Event)), types.Error) {
  case chunk.blocked {
    Some(reason) -> Error(refusal.blocked(reason))
    None -> {
      let #(blocks, events) =
        list.fold(chunk.parts, #(state.blocks, []), fn(acc, part) {
          let #(blocks, new) = add(acc.0, part)
          #(blocks, list.append(acc.1, new))
        })
      Ok(#(
        State(
          blocks,
          option.or(chunk.usage, state.usage),
          option.or(chunk.finish, state.finish),
        ),
        events,
      ))
    }
  }
}

fn add(blocks: List(Block), part: Part) -> #(List(Block), List(types.Event)) {
  case part {
    Part(call: Some(#(id, name, arguments)), ..) -> {
      let existing = calls(blocks)
      let index = list.length(existing)
      let id = case id == "" || list.any(existing, fn(call) { call.id == id }) {
        True -> call_id()
        False -> id
      }
      #([Call(types.ToolCall(id, name, arguments)), ..blocks], [
        types.CallStarted(index, id, name),
        types.ArgumentsDelta(index, name, arguments),
      ])
    }
    Part(text: "", ..) -> #(blocks, [])
    Part(text: text, thought: True, ..) ->
      case blocks {
        [Thought(previous), ..rest] -> #([Thought([text, ..previous]), ..rest], [
          types.ThinkingDelta(text),
        ])
        _ -> #([Thought([text]), ..blocks], [types.ThinkingDelta(text)])
      }
    Part(text: text, ..) ->
      case blocks {
        [Text(previous), ..rest] -> #([Text([text, ..previous]), ..rest], [
          types.TextDelta(0, 0, text),
        ])
        _ -> #([Text([text]), ..blocks], [types.TextDelta(0, 0, text)])
      }
  }
}

fn calls(blocks: List(Block)) -> List(types.ToolCall) {
  blocks
  |> list.filter_map(fn(block) {
    case block {
      Call(call) -> Ok(call)
      _ -> Error(Nil)
    }
  })
  |> list.reverse
}

fn finish(state: State) -> Result(types.Turn, types.Error) {
  let blocks = list.reverse(state.blocks)
  case state.finish {
    // Even a nonempty body can be truncated midway through a function call.
    None -> Error(types.UnexpectedEnd)
    Some(stop) -> {
      let all_calls = calls(state.blocks)
      let finish = finish_reason(stop, all_calls)
      // The loop executes any nonempty tool_calls regardless of finish.
      // Never publish calls from a limited, filtered or failed completion.
      let calls = case finish {
        types.ToolCalls -> all_calls
        _ -> []
      }
      let joined = fn(pick) { blocks |> list.filter_map(pick) |> string.concat }
      let text =
        joined(fn(block) {
          case block {
            Text(chunks) -> Ok(flat(chunks))
            _ -> Error(Nil)
          }
        })
      let thinking =
        joined(fn(block) {
          case block {
            Thought(chunks) -> Ok(flat(chunks))
            _ -> Error(Nil)
          }
        })
      use item <- result.map(
        types.replay_from_json(
          types.ChatCompletions,
          message(text, thinking, calls),
        )
        |> result.map_error(fn(error) {
          types.InvalidEvent(
            "could not build the Gemini replay message: "
            <> decoding.json_error(error),
          )
        }),
      )
      let call_indices =
        list.index_map(calls, fn(call, index) { #(call.id, index) })
      types.Turn(
        None,
        [item],
        calls,
        state.usage,
        finish,
        None,
        call_indices,
        None,
      )
    }
  }
}

fn finish_reason(stop: Stop, calls: List(types.ToolCall)) -> types.Finish {
  case stop.reason {
    "STOP" ->
      case calls {
        [] -> types.Complete
        _ -> types.ToolCalls
      }
    "MAX_TOKENS" -> types.LengthLimit
    "SAFETY"
    | "RECITATION"
    | "PROHIBITED_CONTENT"
    | "BLOCKLIST"
    | "SPII"
    | "IMAGE_SAFETY" -> types.content_filtered(Some(stop.reason), stop.message)
    other -> types.OtherFinish(other)
  }
}

fn message(
  text: String,
  thinking: String,
  calls: List(types.ToolCall),
) -> json.Json {
  let content = case text {
    "" -> json.null()
    text -> json.string(text)
  }
  replay.message(content, thinking, None, calls)
}

fn flat(chunks: List(String)) -> String {
  chunks |> list.reverse |> string.concat
}

fn call_id() -> String {
  "call_"
  <> {
    crypto.strong_random_bytes(9)
    |> bit_array.base16_encode
    |> string.lowercase
  }
}

// Validate object containers too: optional fields alone would accept a
// scalar/null container as if every field were absent.
fn object(decoder: decode.Decoder(a)) -> decode.Decoder(a) {
  use _ <- decode.then(decode.dict(decode.string, decode.dynamic))
  decoder
}

fn present(decoder: decode.Decoder(a)) -> decode.Decoder(Option(a)) {
  use value <- decode.then(decoder)
  decode.success(Some(value))
}

fn chunk_decoder() -> decode.Decoder(Chunk) {
  let candidate =
    object({
      use parts <- decode.optional_field(
        "content",
        [],
        object({
          use parts <- decode.optional_field(
            "parts",
            [],
            decode.list(part_decoder()),
          )
          decode.success(parts)
        }),
      )
      use finish <- decode.optional_field(
        "finishReason",
        None,
        present(decode.string),
      )
      use message <- decode.optional_field(
        "finishMessage",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(parts, option.map(finish, Stop(_, message))))
    })
  object({
    use candidates <- decode.optional_field(
      "candidates",
      [],
      decode.list(candidate),
    )
    use usage <- decode.optional_field(
      "usageMetadata",
      None,
      present(usage_decoder()),
    )
    use blocked <- decode.optional_field(
      "promptFeedback",
      None,
      object({
        use reason <- decode.optional_field(
          "blockReason",
          None,
          present(decode.string),
        )
        decode.success(reason)
      }),
    )
    let #(parts, finish) = case candidates {
      [first, ..] -> first
      [] -> #([], None)
    }
    decode.success(Chunk(parts, finish, usage, blocked))
  })
}

/// What `chunk_decoder` reads from a chunk without an error, prompt
/// feedback, or function call and with at most one candidate, read with the
/// field readers. Error(Nil) for anything else, which the decoders then read.
fn text_chunk(value: dynamic.Dynamic) -> Result(Chunk, Nil) {
  use <- fields.require(
    fields.absent(value, "error") && fields.absent(value, "promptFeedback"),
  )
  use candidates <- result.try(fields.list_or_empty(value, "candidates"))
  use #(parts, finish) <- result.try(case candidates {
    [] -> Ok(#([], None))
    [candidate] -> text_candidate(candidate)
    _ -> Error(Nil)
  })
  use usage <- result.try(fields.present_object(value, "usageMetadata"))
  use usage <- result.map(case usage {
    Some(usage) -> read_usage(usage) |> result.map(Some)
    None -> Ok(None)
  })
  Chunk(parts, finish, usage, None)
}

fn text_candidate(
  candidate: dynamic.Dynamic,
) -> Result(#(List(Part), Option(Stop)), Nil) {
  use content <- result.try(fields.present_object(candidate, "content"))
  use parts <- result.try(case content {
    Some(content) ->
      fields.list_or_empty(content, "parts")
      |> result.try(list.try_map(_, text_part))
    None -> Ok([])
  })
  use finish <- result.try(fields.present_string(candidate, "finishReason"))
  use message <- result.map(fields.present_string(candidate, "finishMessage"))
  #(parts, option.map(finish, Stop(_, message)))
}

fn text_part(part: dynamic.Dynamic) -> Result(Part, Nil) {
  use <- fields.require(fields.absent(part, "functionCall"))
  use text <- result.try(fields.string_or(part, "text", ""))
  use thought <- result.map(fields.bool_or(part, "thought", False))
  Part(text, thought, None)
}

fn read_usage(usage: dynamic.Dynamic) -> Result(types.Usage, Nil) {
  use prompt <- result.try(fields.int_or(usage, "promptTokenCount", 0))
  use candidates <- result.try(fields.int_or(usage, "candidatesTokenCount", 0))
  use cached <- result.try(fields.present_int(usage, "cachedContentTokenCount"))
  use thoughts <- result.map(fields.present_int(usage, "thoughtsTokenCount"))
  to_usage(prompt, candidates, cached, thoughts)
}

fn part_decoder() -> decode.Decoder(Part) {
  object({
    use text <- decode.optional_field("text", "", decode.string)
    use thought <- decode.optional_field("thought", False, decode.bool)
    use call <- decode.optional_field(
      "functionCall",
      None,
      present(
        object(
          function_call({
            use _ <- decode.then(decode.dict(decode.string, decode.dynamic))
            decode.dynamic
          }),
        )
        |> decode.map(fn(call) {
          #(call.0, call.1, json.to_string(types.encode_value(call.2)))
        }),
      ),
    )
    decode.success(Part(text, thought, call))
  })
}

/// Decode a Gemini function call with the argument shape accepted by its endpoint.
fn function_call(
  arguments: decode.Decoder(dynamic.Dynamic),
) -> decode.Decoder(#(String, String, dynamic.Dynamic)) {
  use id <- decode.optional_field("id", "", decode.string)
  use name <- decode.field("name", decode.string)
  use args <- decode.optional_field("args", dynamic.properties([]), arguments)
  decode.success(#(id, name, args))
}

fn usage_decoder() -> decode.Decoder(types.Usage) {
  object({
    use prompt <- decode.optional_field("promptTokenCount", 0, decode.int)
    use candidates <- decode.optional_field(
      "candidatesTokenCount",
      0,
      decode.int,
    )
    use cached <- decode.optional_field(
      "cachedContentTokenCount",
      None,
      present(decode.int),
    )
    use thoughts <- decode.optional_field(
      "thoughtsTokenCount",
      None,
      present(decode.int),
    )
    decode.success(to_usage(prompt, candidates, cached, thoughts))
  })
}

/// Gemini reports candidate and thinking token counts separately.
fn to_usage(
  prompt: Int,
  candidates: Int,
  cached: Option(Int),
  thoughts: Option(Int),
) -> types.Usage {
  types.Usage(
    prompt,
    candidates + option.unwrap(thoughts, 0),
    cached,
    None,
    None,
    None,
    thoughts,
  )
}
