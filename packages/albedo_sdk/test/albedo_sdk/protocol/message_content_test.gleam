//// Property checks for unified `ReplayItem` decoding (`message_content`) and
//// shared transcript serialization (`transcript`) across summary, retrieval,
//// archive, and source-fallback formats.

import albedo_model as types
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/message_content
import albedo_sdk/projection
import albedo_sdk/tool
import albedo_sdk/transcript
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

fn token_gen() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("alpha"), [
      qcheck.return("beta"),
      qcheck.return("gamma"),
      qcheck.return("step_1"),
      qcheck.return("line\nbreak"),
      qcheck.return("é"),
    ])
  use parts <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 3)))
  "v_" <> string.join(parts, "_")
}

fn optional_text_gen() -> Generator(Option(String)) {
  qcheck.from_generators(qcheck.return(None), [
    qcheck.return(Some("")),
    qcheck.map(token_gen(), Some),
  ])
}

fn tool_call_gen() -> Generator(types.ToolCall) {
  use id <- qcheck.bind(token_gen())
  use name <- qcheck.bind(
    qcheck.from_generators(qcheck.return("shell"), [
      qcheck.return("read_file"),
      qcheck.return("python"),
    ]),
  )
  use arg_val <- qcheck.bind(token_gen())
  use count <- qcheck.map(qcheck.bounded_int(1, 99))
  let arguments =
    json.object([
      #("cmd", json.string(arg_val)),
      #("limit", json.int(count)),
    ])
    |> json.to_string
  types.ToolCall(id: "call_" <> id, name:, arguments:)
}

fn make_entry(input: types.Input, provider: String) -> transcript.Entry {
  transcript.Entry(
    input:,
    timestamp: None,
    provider: Some(provider),
    thought_ms: None,
    source: None,
    phase: None,
    stamped: False,
  )
}

fn contains(haystack: String, needle: String) -> Bool {
  case string.split(haystack, needle) {
    [_] -> False
    _ -> True
  }
}

fn chat_null_tool_calls_gen() -> Generator(
  #(Option(String), Option(String), Option(String), Bool),
) {
  qcheck.tuple4(
    optional_text_gen(),
    qcheck.from_generators(qcheck.return(None), [qcheck.map(token_gen(), Some)]),
    qcheck.from_generators(qcheck.return(None), [qcheck.map(token_gen(), Some)]),
    qcheck.from_generators(qcheck.return(True), [qcheck.return(False)]),
  )
}

pub fn chat_tool_calls_null_decoded_cleanly_property_test() -> Nil {
  use #(content, refusal, thinking, null_calls) <- albedo_property.run(
    150,
    chat_null_tool_calls_gen(),
  )
  let fields = [
    #("role", json.string("assistant")),
    #("content", case content {
      Some(value) -> json.string(value)
      None -> json.null()
    }),
  ]
  let fields = case refusal {
    Some(value) -> [#("refusal", json.string(value)), ..fields]
    None -> fields
  }
  let fields = case thinking {
    Some(value) -> [#("reasoning_content", json.string(value)), ..fields]
    None -> fields
  }
  let fields = case null_calls {
    True -> [#("tool_calls", json.null()), ..fields]
    False -> fields
  }
  let body = json.object(fields) |> json.to_string
  let assert Ok(item) =
    json.parse(body, types.replay_decoder(types.ChatCompletions))

  let expected_text = option.unwrap(content, "")
  assert message_content.replay_parts(item)
    == Ok(message_content.ReplayParts(
      text: expected_text,
      refusal:,
      calls: [],
      spoken: expected_text <> option.unwrap(refusal, ""),
    ))
  // The archive's stricter reading keeps a null `tool_calls` as raw JSON,
  // as snapcompact always archived it (archive_bytes_test).
  let archived = case null_calls {
    True -> Error(Nil)
    False -> Ok(#(expected_text, []))
  }
  assert message_content.assistant_parts(item) == archived
  assert compaction.assistant_parts(item) == archived
  assert message_content.output_text(item) == expected_text
  assert message_content.calls(types.Replay(item)) == []

  let input = types.Replay(item)
  let rendered = [
    compaction.render_summary_input(input),
    tool.row_text(input),
    transcript.format_input(input, transcript.source_format()),
  ]
  list.each(rendered, fn(text) {
    assert !contains(text, "[assistant provider item]")
  })

  // Cross-provider projection also reads content + refusal without failing on `"tool_calls": null`.
  let projected =
    projection.for_model(
      [make_entry(input, "other")],
      "openai",
      types.Responses,
      fn(x) { x },
    )
  assert case projected {
    Ok(_) -> True
    Error(_) -> False
  }
}

type MsgPart {
  OutText(String)
  OutRefusal(String)
  MissingText
}

fn msg_part_gen() -> Generator(MsgPart) {
  qcheck.from_generators(qcheck.map(token_gen(), OutText), [
    qcheck.map(token_gen(), OutRefusal),
    qcheck.return(MissingText),
  ])
}

fn responses_case_gen() -> Generator(
  #(List(Option(String)), List(Option(String)), Option(String), List(MsgPart)),
) {
  qcheck.tuple4(
    qcheck.generic_list(optional_text_gen(), qcheck.bounded_int(0, 4)),
    qcheck.generic_list(optional_text_gen(), qcheck.bounded_int(0, 4)),
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some("ENC_BLOB")),
    ]),
    qcheck.generic_list(msg_part_gen(), qcheck.bounded_int(0, 4)),
  )
}

fn reasoning_part_json(kind: String, text: Option(String)) -> json.Json {
  case text {
    Some(value) ->
      json.object([#("type", json.string(kind)), #("text", json.string(value))])
    None -> json.object([#("type", json.string(kind))])
  }
}

pub fn responses_reasoning_and_message_parts_property_test() -> Nil {
  use #(summary_parts, content_parts, encrypted, msg_parts) <- albedo_property.run(
    150,
    responses_case_gen(),
  )
  assert_reasoning_parts(summary_parts, content_parts, encrypted)

  let encoded_msg_parts = encode_message_parts(msg_parts)
  let msg_body =
    json.object([
      #("type", json.string("message")),
      #("role", json.string("assistant")),
      #("content", json.preprocessed_array(encoded_msg_parts)),
    ])
    |> json.to_string
  let assert Ok(msg_item) =
    json.parse(msg_body, types.replay_decoder(types.Responses))

  let expected_texts =
    list.filter_map(msg_parts, fn(part) {
      case part {
        OutText(value) -> Ok(value)
        _ -> Error(Nil)
      }
    })
    |> string.concat
  let expected_refusals =
    list.filter_map(msg_parts, fn(part) {
      case part {
        OutRefusal(value) -> Ok(value)
        _ -> Error(Nil)
      }
    })
  let expected_refusal = case expected_refusals {
    [] -> None
    _ -> Some(string.concat(expected_refusals))
  }
  // Text and refusals as the message ordered them, interleaved.
  let expected_spoken =
    list.filter_map(msg_parts, fn(part) {
      case part {
        OutText(value) | OutRefusal(value) -> Ok(value)
        _ -> Error(Nil)
      }
    })
    |> string.concat
  assert message_content.replay_parts(msg_item)
    == Ok(message_content.ReplayParts(
      text: expected_texts,
      refusal: expected_refusal,
      calls: [],
      spoken: expected_spoken,
    ))
  // Another provider reads what was said in the order it was said: a
  // refusal between two answers stays between them.
  case list.contains(msg_parts, MissingText), expected_spoken {
    True, _ | False, "" -> Nil
    False, spoken -> {
      let assert Ok(projected) =
        projection.for_model(
          [make_entry(types.Replay(msg_item), "openai")],
          "other",
          types.ChatCompletions,
          fn(x) { x },
        )
      assert list.map(projected, message_content.visible_assistant_text)
        == [Some(spoken)]
    }
  }
}

fn assert_reasoning_parts(
  summary_parts: List(Option(String)),
  content_parts: List(Option(String)),
  encrypted: Option(String),
) -> Nil {
  let base = [
    #("type", json.string("reasoning")),
    #("id", json.string("rs_1")),
    #(
      "summary",
      json.array(summary_parts, reasoning_part_json("summary_text", _)),
    ),
    #(
      "content",
      json.array(content_parts, reasoning_part_json("reasoning_text", _)),
    ),
  ]
  let reasoning_fields = case encrypted {
    Some(blob) -> [#("encrypted_content", json.string(blob)), ..base]
    None -> base
  }
  let assert Ok(reasoning_item) =
    json.object(reasoning_fields)
    |> json.to_string
    |> json.parse(types.replay_decoder(types.Responses))

  let expected_summary =
    option.values(summary_parts) |> list.filter(fn(s) { s != "" })
  let expected_content =
    option.values(content_parts) |> list.filter(fn(s) { s != "" })
  let expected_both =
    list.append(expected_summary, expected_content)
    |> list.unique
    |> string.join("\n")

  assert message_content.summary_thinking_text(reasoning_item) == expected_both
  assert compaction.assistant_thinking(reasoning_item) == expected_both
  let expected_thinking = case expected_summary {
    [] -> string.join(expected_content, "\n\n")
    _ -> string.join(expected_summary, "\n\n")
  }
  assert message_content.thinking_text(reasoning_item) == expected_thinking
  assert !contains(
    compaction.render_summary_input(types.Replay(reasoning_item)),
    "ENC_BLOB",
  )
}

fn encode_message_parts(msg_parts: List(MsgPart)) -> List(json.Json) {
  list.map(msg_parts, fn(part) {
    case part {
      OutText(value) ->
        json.object([
          #("type", json.string("output_text")),
          #("text", json.string(value)),
        ])
      OutRefusal(value) ->
        json.object([
          #("type", json.string("refusal")),
          #("refusal", json.string(value)),
        ])
      MissingText -> json.object([#("type", json.string("output_text"))])
    }
  })
}

fn chat_replay_gen() -> Generator(#(Option(String), List(types.ToolCall))) {
  qcheck.tuple2(
    optional_text_gen(),
    qcheck.generic_list(tool_call_gen(), qcheck.bounded_int(1, 3)),
  )
}

pub fn chat_replay_preserves_calls_across_formats_property_test() -> Nil {
  use #(content, calls) <- albedo_property.run(120, chat_replay_gen())
  let content_json = case content {
    Some(value) -> json.string(value)
    None -> json.null()
  }
  let encoded_calls =
    list.map(calls, fn(call) {
      json.object([
        #("id", json.string(call.id)),
        #("type", json.string("function")),
        #(
          "function",
          json.object([
            #("name", json.string(call.name)),
            #("arguments", json.string(call.arguments)),
          ]),
        ),
      ])
    })
  let body =
    json.object([
      #("role", json.string("assistant")),
      #("content", content_json),
      #("tool_calls", json.preprocessed_array(encoded_calls)),
    ])
    |> json.to_string
  let assert Ok(item) =
    json.parse(body, types.replay_decoder(types.ChatCompletions))
  let input = types.Replay(item)

  assert message_content.assistant_parts(item)
    == Ok(#(option.unwrap(content, ""), calls))
  assert compaction.assistant_parts(item)
    == Ok(#(option.unwrap(content, ""), calls))

  let summary = compaction.render_summary_input(input)
  let retrieval = tool.row_text(input)
  let archive =
    transcript.format_input(input, transcript.archive_format(200, 200, 200))
  let source = transcript.format_input(input, transcript.source_format())

  assert summary == transcript.format_input(input, transcript.summary_format())
  assert retrieval
    == transcript.format_input(input, transcript.retrieval_format())
  // Required by `search.running_call`:
  assert case string.split_once(retrieval, "[assistant]\n") {
    Ok(#("", _)) -> True
    _ -> False
  }

  list.each(calls, fn(call) {
    assert contains(summary, "[assistant call " <> call.name <> "]\n")
    assert contains(retrieval, "\n[call " <> call.name <> "]\n")
    assert contains(archive, "  → " <> call.name <> "(")
    assert contains(source, "[call " <> call.name <> "]\n")
  })
}

pub fn responses_function_call_preserves_call_across_formats_property_test() -> Nil {
  use call <- albedo_property.run(100, tool_call_gen())
  let body =
    json.object([
      #("type", json.string("function_call")),
      #("call_id", json.string(call.id)),
      #("name", json.string(call.name)),
      #("arguments", json.string(call.arguments)),
    ])
    |> json.to_string
  let assert Ok(item) = json.parse(body, types.replay_decoder(types.Responses))
  let input = types.Replay(item)

  assert message_content.assistant_parts(item) == Ok(#("", [call]))
  assert contains(
    compaction.render_summary_input(input),
    "[assistant call " <> call.name <> "]\n",
  )
  assert contains(tool.row_text(input), "\n[call " <> call.name <> "]\n")
  assert contains(
    transcript.format_input(input, transcript.archive_format(200, 200, 200)),
    "  → " <> call.name <> "(",
  )
  assert contains(
    transcript.format_input(input, transcript.source_format()),
    "[call " <> call.name <> "]\n",
  )
}

pub fn text_and_tool_inputs_match_format_contracts_property_test() -> Nil {
  use #(text, id, limit) <- albedo_property.run(
    100,
    qcheck.tuple3(token_gen(), token_gen(), qcheck.bounded_int(1, 5)),
  )
  let user = types.User(text)
  let assistant = types.Assistant(text)
  let tool_out = types.ToolOutput(id, text, [])

  assert compaction.render_summary_input(user) == "[user]\n" <> text
  assert tool.row_text(user) == "[user]\n" <> text
  assert transcript.format_input(user, transcript.source_format())
    == "[user] " <> text

  assert compaction.render_summary_input(assistant) == "[assistant]\n" <> text
  assert tool.row_text(assistant) == "[assistant]\n" <> text
  assert transcript.format_input(assistant, transcript.source_format())
    == "[assistant] " <> text

  assert compaction.render_summary_input(tool_out)
    == "[tool output " <> id <> "]\n" <> text
  assert tool.row_text(tool_out) == "[tool " <> id <> "]\n" <> text
  assert transcript.format_input(tool_out, transcript.source_format())
    == "[tool output " <> id <> "] " <> text

  let long = string.repeat("a", limit + 4)
  let truncated =
    transcript.format_input(
      types.User(long),
      transcript.archive_format(limit, limit, limit),
    )
  assert truncated == "¶user: " <> string.repeat("a", limit) <> " [+truncated]"
  assert int.to_string(limit) != ""
}

/// Regression: a Chat Completions message whose `reasoning_details` was an
/// object failed the shared decoder, so its calls were lost and pairing
/// dropped their results. Details the decoder does not read never fail it.
pub fn calls_survive_any_reasoning_details_property_test() -> Nil {
  use #(calls, details) <- albedo_property.run(
    100,
    qcheck.tuple2(
      qcheck.generic_list(tool_call_gen(), qcheck.bounded_int(1, 3)),
      qcheck.from_generators(qcheck.return(json.object([])), [
        qcheck.return(json.null()),
        qcheck.return(json.string("opaque")),
        qcheck.return(json.preprocessed_array([json.object([])])),
        qcheck.return(json.object([#("type", json.string("text"))])),
      ]),
    ),
  )
  let body =
    json.object([
      #("role", json.string("assistant")),
      #("content", json.string("calling")),
      #(
        "tool_calls",
        json.array(calls, fn(call) {
          json.object([
            #("id", json.string(call.id)),
            #("type", json.string("function")),
            #(
              "function",
              json.object([
                #("name", json.string(call.name)),
                #("arguments", json.string(call.arguments)),
              ]),
            ),
          ])
        }),
      ),
      #("reasoning_details", details),
    ])
    |> json.to_string
  let assert Ok(item) =
    json.parse(body, types.replay_decoder(types.ChatCompletions))
  assert message_content.calls(types.Replay(item)) == calls
}

/// Regression: a Chat Completions message read whole, so one malformed
/// sibling field (a numeric `refusal`, an object `content`, a string
/// `tool_calls`) failed it, and its valid calls went unpaired or its answer
/// text went unshown. Calls and text read apart; only the whole reading that
/// cross-provider projection rebuilds an item from still refuses the item.
pub fn a_malformed_sibling_hides_neither_calls_nor_text_property_test() -> Nil {
  use #(text, calls, bad) <- albedo_property.run(
    150,
    qcheck.tuple3(
      token_gen(),
      qcheck.generic_list(tool_call_gen(), qcheck.bounded_int(1, 3)),
      qcheck.from_generators(qcheck.return(#("refusal", json.int(7))), [
        qcheck.return(#("refusal", json.object([]))),
        qcheck.return(#("content", json.int(7))),
        qcheck.return(#("content", json.preprocessed_array([json.int(1)]))),
        qcheck.return(#("tool_calls", json.string("calls"))),
        qcheck.return(#("tool_calls", json.object([]))),
      ]),
    ),
  )
  let fields = [
    #("content", json.string(text)),
    #(
      "tool_calls",
      json.array(calls, fn(call) {
        json.object([
          #("id", json.string(call.id)),
          #("type", json.string("function")),
          #(
            "function",
            json.object([
              #("name", json.string(call.name)),
              #("arguments", json.string(call.arguments)),
            ]),
          ),
        ])
      }),
    ),
  ]
  let fields = [
    #("role", json.string("assistant")),
    bad,
    ..list.filter(fields, fn(field) { field.0 != bad.0 })
  ]
  let assert Ok(item) =
    json.parse(
      json.to_string(json.object(fields)),
      types.replay_decoder(types.ChatCompletions),
    )
  let input = types.Replay(item)
  let want_calls = case bad.0 {
    "tool_calls" -> []
    _ -> calls
  }
  let want_text = case bad.0 {
    "content" -> ""
    _ -> text
  }
  assert message_content.calls(input) == want_calls
  assert message_content.output_text(item) == want_text
  assert message_content.visible_assistant_text(input)
    == case want_text {
      "" -> None
      text -> Some(text)
    }
  let retrieval = tool.row_text(input)
  list.each(want_calls, fn(call) {
    assert contains(retrieval, "[call " <> call.name <> "]\n")
  })
  assert want_text == "" || contains(retrieval, want_text)
  assert message_content.replay_parts(item) == Error(Nil)
}
