import albedo_bytes/term
import albedo_json/decoding
import albedo_json/fields
import albedo_model as types
import albedo_model/cost
import albedo_model/reasoning
import albedo_openai/refusal
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub opaque type State {
  State(
    response_id: Option(String),
    content: Option(List(String)),
    refusal: Option(List(String)),
    reasoning: reasoning.State,
    tools: Dict(Int, ToolBuilder),
    usage: Option(types.Usage),
    finish: Option(types.Finish),
    terminal: Bool,
    /// How the frames of this route name a price, when they name one.
    cost: cost.Reader,
  )
}

type ToolBuilder {
  ToolBuilder(
    id: Option(String),
    name: Option(String),
    arguments: List(String),
    /// The id the call was announced with once its id and name were known,
    /// made unique among the turn's calls; the finished call keeps it.
    announced: Option(String),
  )
}

type Chunk {
  Chunk(id: Option(String), choices: List(Choice), usage: Option(types.Usage))
}

type Choice {
  Choice(index: Int, delta: Delta, finish: Option(String))
}

type Delta {
  Delta(
    role: Option(String),
    content: Option(String),
    refusal: Option(String),
    reasoning: reasoning.Delta,
    tools: List(ToolFragment),
  )
}

type ToolFragment {
  ToolFragment(
    index: Int,
    id: Option(String),
    name: Option(String),
    arguments: Option(String),
  )
}

pub fn new(reader: cost.Reader) -> State {
  State(
    None,
    None,
    None,
    reasoning.new(),
    dict.new(),
    None,
    None,
    False,
    reader,
  )
}

pub fn feed(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  case state.terminal, data {
    True, _ -> Error(types.InvalidEvent("chat chunk after [DONE]"))
    False, "[DONE]" -> finish(state)
    False, _ -> {
      use value <- result.try(
        json.parse(data, decode.dynamic)
        |> result.map_error(fn(error) {
          types.InvalidEvent(
            "invalid chat JSON: " <> decoding.json_error(error),
          )
        }),
      )
      use chunk <- result.try(case text_chunk(value) {
        Ok(chunk) -> Ok(chunk)
        Error(Nil) -> decode_chunk(value)
      })
      use #(state, events, turn) <- result.try(apply_chunk(state, chunk))
      Ok(#(state, list.append(events, cost.event(state.cost, value)), turn))
    }
  }
}

fn decode_chunk(value: dynamic.Dynamic) -> Result(Chunk, types.Error) {
  let error_decoder =
    decode.optionally_at(
      ["error", "message"],
      None,
      decode.map(decode.string, Some),
    )
  case decode.run(value, error_decoder) {
    Ok(Some(message)) -> Error(refusal.event(value, message))
    _ ->
      decode.run(value, chunk_decoder())
      |> result.map_error(fn(error) {
        types.InvalidEvent(
          "invalid chat completion chunk: " <> decoding.decode_errors(error),
        )
      })
  }
}

/// The chunk most of a stream is, read without the decoders: one choice at
/// index 0, no finish, usage or error, and a delta of only text, refusal,
/// reasoning text, and tool call fragments. Error(Nil) for anything else,
/// which they then read.
fn text_chunk(value: dynamic.Dynamic) -> Result(Chunk, Nil) {
  use <- fields.require(
    fields.missing(value, "error") && fields.missing(value, "usage"),
  )
  use id <- result.try(fields.optional_string(value, "id"))
  use choices <- result.try(fields.list(value, "choices"))
  use choice <- result.try(case choices {
    [choice] -> Ok(choice)
    _ -> Error(Nil)
  })
  use index <- result.try(fields.int(choice, "index"))
  use <- fields.require(index == 0 && fields.missing(choice, "finish_reason"))
  use delta <- result.try(fields.object(choice, "delta"))
  use <- fields.require(fields.empty_except(delta, delta_fields))
  use role <- result.try(fields.optional_string(delta, "role"))
  use <- fields.require(role == None || role == Some("assistant"))
  use content <- result.try(fields.optional_string(delta, "content"))
  use refusal <- result.try(fields.optional_string(delta, "refusal"))
  use reasoning <- result.try(reasoning.read_text(delta))
  use tools <- result.map(case fields.missing(delta, "tool_calls") {
    True -> Ok([])
    False ->
      fields.list(delta, "tool_calls") |> result.try(list.try_map(_, fragment))
  })
  let delta =
    Delta(role, non_empty(content), non_empty(refusal), reasoning, tools)
  Chunk(id, [Choice(0, delta, None)], None)
}

/// The fields the fast path reads on its own. A delta carrying anything else
/// takes the decoder below, which reads the same fields and ignores the rest.
const delta_fields = [
  "role",
  "content",
  "refusal",
  "tool_calls",
  "reasoning_opaque",
  ..reasoning.text_fields
]

/// What `tool_fragment_decoder` reads from a fragment of the usual shape.
fn fragment(value: dynamic.Dynamic) -> Result(ToolFragment, Nil) {
  use index <- result.try(fields.int(value, "index"))
  use id <- result.try(fields.optional_string(value, "id"))
  use kind <- result.try(fields.optional_string(value, "type"))
  use <- fields.require(kind == None || kind == Some("function"))
  use #(name, arguments) <- result.map(case fields.missing(value, "function") {
    True -> Ok(#(None, None))
    False -> {
      use function <- result.try(fields.object(value, "function"))
      use name <- result.try(fields.optional_string(function, "name"))
      use arguments <- result.map(fields.optional_string(function, "arguments"))
      #(non_empty(name), non_empty(arguments))
    }
  })
  ToolFragment(index, non_empty(id), name, arguments)
}

fn non_empty(value: Option(String)) -> Option(String) {
  case value {
    Some("") -> None
    other -> other
  }
}

fn chunk_decoder() -> decode.Decoder(Chunk) {
  use id <- decode.optional_field("id", None, decode.optional(decode.string))
  use choices <- decode.field("choices", decode.list(choice_decoder()))
  use usage <- decode.optional_field(
    "usage",
    None,
    decode.optional(types.usage_decoder(
      "prompt_tokens",
      "completion_tokens",
      "prompt_tokens_details",
      "completion_tokens_details",
    )),
  )
  decode.success(Chunk(id, choices, usage))
}

fn choice_decoder() -> decode.Decoder(Choice) {
  use index <- decode.field("index", decode.int)
  use delta <- decode.field("delta", delta_decoder())
  use finish <- decode.optional_field(
    "finish_reason",
    None,
    decode.optional(decode.string),
  )
  decode.success(Choice(index, delta, finish))
}

/// A delta field this decoder does not read is ignored, whatever it carries,
/// as the chunk's own top-level fields already are. A provider's decoration
/// must not fail a turn that has already streamed: GitHub Copilot's chat route
/// adds an encrypted `reasoning_opaque` blob, and MiniMax M4 (OpenCode Go's
/// chat route) names the model in every delta.
fn delta_decoder() -> decode.Decoder(Delta) {
  use role <- decode.optional_field(
    "role",
    None,
    decode.optional(decode.string),
  )
  use content <- decode.optional_field("content", None, non_empty_string())
  use refusal <- decode.optional_field("refusal", None, non_empty_string())
  use reasoning <- decode.then(reasoning.decoder())
  use tools <- decode.optional_field(
    "tool_calls",
    [],
    decode.optional(decode.list(tool_fragment_decoder()))
      |> decode.map(option.unwrap(_, [])),
  )
  case role {
    Some(role) if role != "assistant" ->
      decode.failure(
        Delta(Some(role), content, refusal, reasoning, tools),
        "assistant role",
      )
    _ -> decode.success(Delta(role, content, refusal, reasoning, tools))
  }
}

fn non_empty_string() -> decode.Decoder(Option(String)) {
  decode.optional(decode.string) |> decode.map(non_empty)
}

fn tool_fragment_decoder() -> decode.Decoder(ToolFragment) {
  use index <- decode.field("index", decode.int)
  use id <- decode.optional_field("id", None, non_empty_string())
  use kind <- decode.optional_field(
    "type",
    None,
    decode.optional(decode.string),
  )
  use function <- decode.optional_field(
    "function",
    None,
    decode.optional(function_fragment_decoder()),
  )
  let #(name, arguments) = option.unwrap(function, #(None, None))
  case kind {
    Some(kind) if kind != "function" ->
      decode.failure(ToolFragment(index, id, None, None), "function tool call")
    _ -> decode.success(ToolFragment(index, id, name, arguments))
  }
}

fn function_fragment_decoder() -> decode.Decoder(
  #(Option(String), Option(String)),
) {
  use name <- decode.optional_field("name", None, non_empty_string())
  use arguments <- decode.optional_field("arguments", None, non_empty_string())
  decode.success(#(name, arguments))
}

fn apply_chunk(
  state: State,
  chunk: Chunk,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  let Chunk(chunk_id, choices, chunk_usage) = chunk
  let #(id, started) = types.merge_response_id(state.response_id, chunk_id)
  use #(content, refusal, reasoning, tools, finish, delta_events) <- result.try(
    case choices {
      [] ->
        Ok(
          #(
            state.content,
            state.refusal,
            state.reasoning,
            state.tools,
            state.finish,
            [],
          ),
        )
      [Choice(0, delta, choice_finish)] -> {
        use finish <- result.try(merge_finish(
          state.finish,
          choice_finish,
          delta,
        ))
        let Delta(_, content_delta, refusal_delta, reasoning_delta, fragments) =
          delta
        let reasoning = reasoning.append(state.reasoning, reasoning_delta)
        use #(tools, call_events) <- result.try(merge_fragments(
          state.tools,
          fragments,
        ))
        Ok(#(
          append_optional(state.content, content_delta),
          append_optional(state.refusal, refusal_delta),
          reasoning,
          tools,
          finish,
          delta_events(
            content_delta,
            reasoning.stream_text(reasoning_delta),
            call_events,
          ),
        ))
      }
      [Choice(index, _, _)] ->
        Error(types.Unsupported(
          "chat completion choice index "
          <> int.to_string(index)
          <> "; request n=1 and only index 0 is supported",
        ))
      _ -> Error(types.Unsupported("multiple chat completion choices"))
    },
  )
  Ok(#(
    State(
      ..state,
      response_id: id,
      content:,
      refusal:,
      reasoning:,
      tools:,
      finish:,
      usage: option.or(chunk_usage, state.usage),
    ),
    list.append(started, delta_events),
    None,
  ))
}

fn delta_events(
  content: Option(String),
  reasoning: String,
  calls: List(types.Event),
) -> List(types.Event) {
  let thinking = case reasoning {
    "" -> []
    text -> [types.ThinkingDelta(text)]
  }
  let text = case content {
    Some(text) -> [types.TextDelta(0, 0, text)]
    None -> []
  }
  list.flatten([thinking, text, calls])
}

fn append_optional(
  accumulated: Option(List(String)),
  fragment: Option(String),
) -> Option(List(String)) {
  case fragment {
    None -> accumulated
    Some(f) -> Some([f, ..option.unwrap(accumulated, [])])
  }
}

fn flatten(fragments: List(String)) -> String {
  fragments |> list.reverse |> string.concat
}

fn merge_finish(
  current: Option(types.Finish),
  incoming: Option(String),
  delta: Delta,
) -> Result(Option(types.Finish), types.Error) {
  case current {
    None -> Ok(option.map(incoming, finish_reason))
    Some(_) -> {
      let Delta(_, content, refusal, reasoning_delta, tools) = delta
      case
        content == None
        && refusal == None
        && tools == []
        && reasoning.is_empty(reasoning_delta)
        && option.map(incoming, finish_reason) == current
      {
        True -> Ok(current)
        False -> Error(types.InvalidEvent("chat choice after finish reason"))
      }
    }
  }
}

fn finish_reason(reason: String) -> types.Finish {
  case reason {
    "stop" -> types.Complete
    "tool_calls" -> types.ToolCalls
    "length" -> types.LengthLimit
    "content_filter" -> types.content_filtered(None, None)
    other -> types.OtherFinish(other)
  }
}

/// Each fragment's events: the call's announcement the first time its id and
/// name are both known, then the fragment of its arguments.
fn merge_fragments(
  tools: Dict(Int, ToolBuilder),
  fragments: List(ToolFragment),
) -> Result(#(Dict(Int, ToolBuilder), List(types.Event)), types.Error) {
  list.try_fold(fragments, #(tools, []), fn(acc, fragment) {
    let #(tools, events) = acc
    let ToolFragment(index, id, name, arguments) = fragment
    use _ <- result.try(case index < 0 {
      True -> Error(types.InvalidEvent("negative tool call index"))
      False -> Ok(Nil)
    })
    let builder =
      dict.get(tools, index)
      |> result.unwrap(ToolBuilder(None, None, [], None))
    let ToolBuilder(old_id, old_name, old_arguments, announced) = builder
    use id <- result.try(merge_identity(old_id, id, "tool call id"))
    let name = case old_name, name {
      value, None -> value
      None, value -> value
      Some(prefix), Some(suffix) -> Some(prefix <> suffix)
    }
    let #(announced, started) = case announced, id, name {
      None, Some(id), Some(name) -> {
        let id = unique_id(tools, id, index)
        #(Some(id), [types.CallStarted(index, id, name)])
      }
      _, _, _ -> #(announced, [])
    }
    let delta = case fragment.arguments, fragment.name {
      None, None -> []
      fragment_arguments, _ -> [
        types.ArgumentsDelta(
          index,
          option.unwrap(name, ""),
          option.unwrap(fragment_arguments, ""),
        ),
      ]
    }
    let arguments = case arguments {
      Some(fragment) -> [fragment, ..old_arguments]
      None -> old_arguments
    }
    Ok(#(
      dict.insert(tools, index, ToolBuilder(id, name, arguments, announced)),
      list.flatten([events, started, delta]),
    ))
  })
}

/// `id`, or `id_<index>` when another call already took it.
fn unique_id(tools: Dict(Int, ToolBuilder), id: String, index: Int) -> String {
  let taken =
    dict.values(tools)
    |> list.any(fn(builder) { builder.announced == Some(id) })
  case taken {
    True -> id <> "_" <> int.to_string(index)
    False -> id
  }
}

fn merge_identity(
  current: Option(String),
  incoming: Option(String),
  label: String,
) -> Result(Option(String), types.Error) {
  case current, incoming {
    None, value -> Ok(value)
    value, None -> Ok(value)
    Some(current), Some(incoming) if current == incoming -> Ok(Some(current))
    Some(_), Some(_) -> Error(types.InvalidEvent(label <> " changed"))
  }
}

fn finish(
  state: State,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  // Gateways such as GitHub Copilot's Gemini chat route can close a stream
  // with `[DONE]` before the backend emits `finish_reason`, either after an
  // opening id chunk or mid-generation. Treat that as an incomplete stream so
  // the loop retries an empty attempt or salvages and resumes a partial one.
  use finish <- result.try(
    state.finish
    |> option.to_result(types.UnexpectedEnd),
  )
  use #(tools, call_indices) <- result.try(case finish {
    types.ToolCalls -> complete_tools(state.tools)
    _ -> Ok(#([], []))
  })
  // Beside a content filter, `refusal` explains the block. The model did not
  // say it, so it is not replayed as its words.
  let refusal = option.map(state.refusal, flatten)
  let #(finish, refusal) = case finish {
    types.ContentFiltered(..) -> #(types.content_filtered(None, refusal), None)
    _ -> #(finish, refusal)
  }
  let message =
    assistant_message(
      option.map(state.content, flatten),
      refusal,
      state.reasoning,
      tools,
    )
  use output <- result.try(
    decode.run(message, types.replay_decoder(types.ChatCompletions))
    |> result.map(fn(item) { [item] })
    |> result.map_error(fn(error) {
      types.InvalidEvent(
        "invalid accumulated assistant message: "
        <> decoding.decode_errors(error),
      )
    }),
  )
  Ok(#(
    State(
      ..state,
      content: None,
      refusal: None,
      reasoning: reasoning.new(),
      tools: dict.new(),
      finish: Some(finish),
      terminal: True,
    ),
    [],
    Some(types.Turn(
      state.response_id,
      output,
      tools,
      state.usage,
      finish,
      None,
      call_indices,
      None,
    )),
  ))
}

fn complete_tools(
  builders: Dict(Int, ToolBuilder),
) -> Result(#(List(types.ToolCall), List(#(String, Int))), types.Error) {
  builders
  |> dict.to_list
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  |> list.try_fold(#([], []), fn(acc, entry) {
    let #(calls, call_indices) = acc
    case entry.1 {
      ToolBuilder(announced: Some(id), name: Some(name), arguments:, ..) ->
        Ok(
          #([types.ToolCall(id, name, flatten(arguments)), ..calls], [
            #(id, entry.0),
            ..call_indices
          ]),
        )
      _ ->
        Error(types.InvalidEvent(
          "incomplete tool call at index " <> int.to_string(entry.0),
        ))
    }
  })
  |> result.map(fn(acc) { #(list.reverse(acc.0), list.reverse(acc.1)) })
}

fn assistant_message(
  content: Option(String),
  refusal: Option(String),
  reasoning: reasoning.State,
  tools: List(types.ToolCall),
) -> dynamic.Dynamic {
  let fields = [
    #(dynamic.string("role"), dynamic.string("assistant")),
    #(dynamic.string("content"), case content {
      Some(content) -> dynamic.string(content)
      None -> json_null()
    }),
  ]
  let fields = case refusal {
    Some(refusal) -> [
      #(dynamic.string("refusal"), dynamic.string(refusal)),
      ..fields
    ]
    None -> fields
  }
  let fields = list.append(reasoning.fields(reasoning), fields)
  let fields = case tools {
    [] -> fields
    tools -> [
      #(
        dynamic.string("tool_calls"),
        dynamic.list(list.map(tools, tool_dynamic)),
      ),
      ..fields
    ]
  }
  dynamic.properties(fields)
}

fn tool_dynamic(call: types.ToolCall) -> dynamic.Dynamic {
  let types.ToolCall(id, name, arguments) = call
  dynamic.properties([
    #(dynamic.string("id"), dynamic.string(id)),
    #(dynamic.string("type"), dynamic.string("function")),
    #(
      dynamic.string("function"),
      dynamic.properties([
        #(dynamic.string("name"), dynamic.string(name)),
        #(dynamic.string("arguments"), dynamic.string(arguments)),
      ]),
    ),
  ])
}

fn json_null() -> dynamic.Dynamic {
  term.json_null()
}
