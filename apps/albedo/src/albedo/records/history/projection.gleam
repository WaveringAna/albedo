//// Canonical history projection from captured native transcript facts.

import albedo/kernel/commands/tool_progress as progress
import albedo/records/commands/shell_commands
import albedo/records/history/source_pages
import albedo/records/storage/operations
import albedo_bytes/scalars
import albedo_clock
import albedo_model as types
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/letter as mail_value
import albedo_sdk/message_content as events
import albedo_sdk/skills/catalog as skills
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

pub type Part {
  Text(field: String, text: String)
  Value(field: String, value: json.Json)
  Image(field: String, image: types.Image)
  Trace(field: String, trace: json.Json)
  Reference(field: String, entry_id: String, bytes: Int)
}

pub type ToolStatus {
  ToolRunning
  ToolCompleted
  ToolFailed
}

pub type Entry {
  Entry(
    id: String,
    position: Int,
    kind: String,
    turn_id: Option(String),
    input_id: Option(String),
    timestamp: Option(Int),
    parts: List(Part),
    checkpoint: Option(String),
    tool: Option(types.ToolCall),
    /// How the call's live events named it, when recorded with the result.
    progress_call_id: Option(String),
    tool_title: Option(String),
    tool_status: ToolStatus,
    tool_started_at: Option(Int),
    thinking_ms: Option(Int),
    turn_type: String,
    letter: Option(mail_value.Letter),
    phase: Option(String),
    /// Attached files a person sent with a user entry, as recorded at admission.
    files: List(operations.FileMetadata),
  )
}

pub fn project(page: source_pages.SourcePage) -> List(Entry) {
  let answered =
    page.entries
    |> list.filter_map(fn(row) {
      case row.entry.input {
        types.ToolOutput(call_id, _, _) -> Ok(call_id)
        _ -> Error(Nil)
      }
    })
    |> list.append(list.map(page.tools, fn(tool) { tool.call_id }))
    |> set.from_list
  let entries =
    list.flat_map(page.entries, fn(row) {
      let ownership =
        list.find(page.ownership, fn(facts) { facts.position == row.source.seq })
        |> result.unwrap(source_pages.TranscriptOwnership(
          row.source.seq,
          None,
          None,
          None,
          None,
          None,
          None,
          "albedo",
        ))
      case
        list.find(page.shell_commands, fn(c) {
          c.history_seq == Some(row.source.seq)
        })
      {
        Ok(command) -> [
          Entry(
            ..shell_entry(command, row.entry.timestamp),
            turn_id: ownership.turn_id,
          ),
        ]
        Error(_) ->
          project_row(row, ownership, page.tools, page.traces, answered)
      }
    })
  let continuations =
    list.map(page.continuations, fn(marker) {
      Entry(
        "continue-" <> marker.input_id,
        marker.position,
        "continuation",
        marker.turn_id,
        Some(marker.input_id),
        marker.timestamp,
        [Text("text", marker.display.text)],
        None,
        None,
        None,
        None,
        ToolCompleted,
        None,
        None,
        "continue",
        None,
        None,
        [],
      )
    })
  list.append(entries, continuations)
  |> list.sort(fn(a, b) { int.compare(a.position, b.position) })
}

pub fn shell_entry(
  command: shell_commands.Command,
  timestamp: Option(Int),
) -> Entry {
  let position = option.unwrap(command.history_seq, 0)
  Entry(
    int.to_string(position),
    position,
    "shell_command",
    None,
    None,
    timestamp,
    [Value("shell_command", shell_commands.encode(command))],
    None,
    None,
    None,
    None,
    ToolCompleted,
    None,
    None,
    "user",
    None,
    None,
    [],
  )
}

fn project_row(
  source: transcript.SourcedEntry,
  ownership: source_pages.TranscriptOwnership,
  tools: List(source_pages.ToolAssociation),
  traces: List(#(String, json.Json)),
  answered: Set(String),
) -> List(Entry) {
  let item = source.entry
  let id = int.to_string(source.source.seq)
  let entry = entry_builder(source, ownership, id)
  case ownership.image_fit {
    Some(fit) -> [
      entry(
        "-fit",
        "image_fit",
        [
          Text("text", fit.note),
          Value("source_image", json.string(fit.source)),
          Image("image", fit.image),
        ],
        None,
        None,
      ),
    ]
    None ->
      case item.input {
        types.User(text) -> project_user_row(text, ownership, id, entry)
        types.UserImage(text, images) -> [
          entry(
            "",
            "user",
            [
              Text(
                "text",
                option.map(ownership.display, fn(display) { display.text })
                  |> option.unwrap(text),
              ),
              ..list.index_map(images, fn(image, index) {
                Image("image-" <> int.to_string(index), image)
              })
            ],
            Some(id),
            None,
          ),
        ]
        types.Assistant(text) -> [
          entry("", "assistant", [Text("text", text)], Some(id), None),
        ]
        types.ToolOutput(call_id, text, images) -> {
          project_tool_result(
            source,
            tools,
            traces,
            call_id,
            text,
            images,
            entry,
          )
        }
        types.Replay(replay) -> {
          project_replay(
            item.input,
            replay,
            id,
            item.timestamp,
            answered,
            entry,
          )
        }
      }
  }
}

fn turn_type(ownership: source_pages.TranscriptOwnership) -> String {
  case option.map(ownership.display, fn(display) { display.source }) {
    Some(operations.DisplayMail) -> "agent"
    Some(operations.DisplayWebhook) -> "webhook"
    Some(operations.DisplayEvent) -> "event"
    Some(operations.DisplayJob) -> "scheduled"
    Some(operations.DisplayContinue) -> "continue"
    _ ->
      case ownership.kind {
        Some(transcript.Scheduled(_)) -> "scheduled"
        _ -> "user"
      }
  }
}

fn entry_builder(
  source: transcript.SourcedEntry,
  ownership: source_pages.TranscriptOwnership,
  id: String,
) -> fn(String, String, List(Part), Option(String), Option(types.ToolCall)) ->
  Entry {
  let item = source.entry
  fn(suffix, kind, parts, checkpoint, tool) {
    let turn_type = turn_type(ownership)
    let parts = case kind == "assistant" && ownership.speaker != "albedo" {
      True -> [Value("speaker", json.string(ownership.speaker)), ..parts]
      False -> parts
    }
    Entry(
      id <> suffix,
      source.source.seq,
      kind,
      ownership.turn_id,
      ownership.input_id,
      item.timestamp,
      parts,
      checkpoint,
      tool,
      None,
      None,
      ToolCompleted,
      None,
      item.thought_ms,
      turn_type,
      case kind {
        "user" -> ownership.letter
        _ -> None
      },
      case kind {
        "assistant" -> item.phase
        _ -> None
      },
      case kind, ownership.display {
        "user", Some(display) -> display.files
        _, _ -> []
      },
    )
  }
}

fn project_tool_result(
  source: transcript.SourcedEntry,
  tools: List(source_pages.ToolAssociation),
  traces: List(#(String, json.Json)),
  call_id: String,
  text: String,
  images: List(types.Image),
  entry: fn(String, String, List(Part), Option(String), Option(types.ToolCall)) ->
    Entry,
) -> List(Entry) {
  let association =
    list.find(tools, fn(tool) {
      tool.result_position == source.source.seq && tool.call_id == call_id
    })
    |> option.from_result
  let name =
    option.map(association, fn(tool) { tool.name })
    |> option.unwrap("unknown")
  let call_args =
    option.map(association, fn(tool) { option.unwrap(tool.arguments, "") })
    |> option.unwrap("")
  let call = types.ToolCall(call_id, name, call_args)
  let trace =
    json.parse(text, decode.field("cell_id", decode.string, decode.success))
    |> result.replace_error(Nil)
    |> result.try(fn(cell) { list.key_find(traces, cell) })
    |> option.from_result
  let arguments = tool_argument_parts(association)
  let parts =
    [Value("result", json.string(text)), ..arguments]
    |> list.append(
      list.index_map(images, fn(image, index) {
        Image("image-" <> int.to_string(index), image)
      }),
    )
  let parts = case trace {
    Some(trace) -> list.append(parts, [Trace("trace", trace)])
    None -> parts
  }
  let status = case option.map(association, fn(tool) { tool.failed }) {
    Some(True) -> ToolFailed
    _ -> ToolCompleted
  }
  [
    Entry(
      ..entry("", "tool", parts, None, Some(call)),
      progress_call_id: option.then(association, fn(tool) {
        tool.progress_call_id
      }),
      tool_title: option.then(association, fn(tool) { tool.title }),
      tool_status: status,
      tool_started_at: option.then(association, fn(tool) { tool.started_at }),
    ),
  ]
}

fn project_replay(
  input: types.Input,
  replay: types.ReplayItem,
  id: String,
  timestamp: Option(Int),
  answered: Set(String),
  entry: fn(String, String, List(Part), Option(String), Option(types.ToolCall)) ->
    Entry,
) -> List(Entry) {
  let thinking = events.thinking_text(replay)
  let answer = events.output_text(replay)
  let tool_calls = events.calls(input)
  let thought = case thinking {
    "" -> []
    _ -> [
      entry("-thinking", "thinking", [Text("text", thinking)], None, None),
    ]
  }
  let tools =
    tool_calls
    |> list.index_map(fn(call, index) { #(call, index) })
    |> list.filter_map(fn(pair) {
      let #(call, index) = pair
      case set.contains(answered, call.id) {
        True -> Error(Nil)
        False ->
          Ok(
            Entry(
              ..entry(
                "-call-" <> int.to_string(index),
                "tool",
                [Value("arguments", transcript.argument_json(call.arguments))],
                Some(id),
                Some(call),
              ),
              tool_status: ToolRunning,
              tool_started_at: timestamp,
            ),
          )
      }
    })
  let assistant = case answer {
    "" -> []
    _ -> [
      entry("", "assistant", [Text("text", answer)], Some(id), None),
    ]
  }
  let shown = list.append(thought, tools) |> list.append(assistant)
  case shown {
    [] -> [entry("-provider", "assistant", [], Some(id), None)]
    _ -> shown
  }
}

fn project_user_row(
  text: String,
  ownership: source_pages.TranscriptOwnership,
  id: String,
  entry: fn(String, String, List(Part), Option(String), Option(types.ToolCall)) ->
    Entry,
) -> List(Entry) {
  case user_view(text, ownership) {
    None -> []
    Some(#(kind, shown, origin)) -> {
      let metadata = case origin {
        Some(origin) -> [Value("origin", json.string(origin))]
        None -> []
      }
      // a user's slash activation reads as its command; the prompt
      // it submitted names the skill it loaded
      let metadata = case kind, ownership.kind {
        "user", Some(transcript.Activation(_, load)) -> [
          Value("skill", skills.load_json(load)),
          ..metadata
        ]
        _, _ -> metadata
      }
      [
        entry(
          "",
          kind,
          [Text("text", shown), ..metadata],
          case kind {
            "user" -> Some(id)
            _ -> None
          },
          None,
        ),
      ]
    }
  }
}

fn tool_argument_parts(
  association: Option(source_pages.ToolAssociation),
) -> List(Part) {
  case association {
    None -> []
    Some(tool) ->
      case tool.arguments {
        Some(arguments) -> [
          Value("arguments", transcript.argument_json(arguments)),
        ]
        None -> [
          Reference(
            "arguments",
            int.to_string(tool.call_position)
              <> "-call-"
              <> int.to_string(tool.call_index),
            tool.arguments_bytes,
          ),
        ]
      }
  }
}

/// How a user row reads in the history: its kind, text, and origin. A system
/// notice steers the model and reads as nothing; a continuation's marker
/// stands in for its prompt. The row's stored kind decides; a row that has
/// none yet reads as what a person said.
fn user_view(
  text: String,
  ownership: source_pages.TranscriptOwnership,
) -> Option(#(String, String, Option(String))) {
  case ownership.display {
    Some(display) ->
      case display.source {
        operations.DisplayEvent -> Some(#("user", display.text, None))
        operations.DisplayChat
        | operations.DisplayAcp
        | operations.DisplayMail
        | operations.DisplayWebhook
        | operations.DisplayContinue ->
          Some(#(
            "user",
            case ownership.letter {
              Some(letter) if letter.kind != mail_value.Webhook -> letter.body
              _ -> display.text
            },
            None,
          ))
        _ ->
          Some(#(
            "note",
            display.text,
            Some(operations.display_source_name(display.source)),
          ))
      }
    None ->
      case option.unwrap(ownership.kind, transcript.Said(None)) {
        transcript.Notice -> None
        transcript.Note("compaction", body) ->
          Some(#("compaction", body, Some("compaction")))
        transcript.Note(origin, body) -> Some(#("note", body, Some(origin)))
        transcript.Said(shown) ->
          Some(#("user", option.unwrap(shown, text), None))
        transcript.Scheduled(shown) -> Some(#("user", shown, None))
        transcript.Letter -> Some(#("user", text, None))
        transcript.Activation(line, _) -> Some(#("user", line, None))
      }
  }
}

pub fn encode(session_id: String, entry: Entry, byte_budget: Int) -> json.Json {
  let content =
    list.map(entry.parts, encode_part(
      session_id,
      entry.id,
      _,
      byte_budget / int.max(1, list.length(entry.parts)),
    ))
  let complete = list.all(content, fn(part) { part.1 })
  json.object([
    #("id", json.string(entry.id)),
    #("position", json.int(entry.position)),
    #("kind", json.string(entry.kind)),
    #("turn_type", json.string(entry.turn_type)),
    #("mail", json.nullable(entry.letter, mail_metadata)),
    #("turn_id", json.nullable(entry.turn_id, json.string)),
    #("input_id", json.nullable(entry.input_id, json.string)),
    #(
      "created_at",
      json.nullable(entry.timestamp, fn(at) {
        json.string(albedo_clock.format_rfc3339(at))
      }),
    ),
    #("content", json.array(content, fn(part) { part.0 })),
    #("checkpoint_id", json.nullable(entry.checkpoint, json.string)),
    #("content_complete", json.bool(complete)),
    #(
      "tool",
      json.nullable(entry.tool, fn(call) {
        json.object([
          #("name", json.string(call.name)),
          #(
            "status",
            json.string(case entry.tool_status {
              ToolRunning -> "running"
              ToolCompleted -> "completed"
              ToolFailed -> "failed"
            }),
          ),
          #(
            "started_at",
            json.nullable(entry.tool_started_at, fn(at) {
              json.string(albedo_clock.format_rfc3339(at))
            }),
          ),
          #("tool_call_id", json.string(call.id)),
          #(
            "progress_call_id",
            json.nullable(entry.progress_call_id, json.string),
          ),
          #(
            "title",
            json.nullable(
              option.or(entry.tool_title, progress.call_title(call)),
              json.string,
            ),
          ),
        ])
      }),
    ),
    #("thinking_duration_ms", json.nullable(entry.thinking_ms, json.int)),
    #("phase", json.nullable(entry.phase, json.string)),
    ..case entry.files {
      [] -> []
      files -> [
        #(
          "files",
          json.array(files, fn(file) {
            json.object([
              #("name", json.string(file.name)),
              #("size", json.int(file.bytes)),
            ])
          }),
        ),
      ]
    }
  ])
}

fn reference(
  session: String,
  id: String,
  field: String,
  bytes: Int,
) -> json.Json {
  json.object([
    #(
      "url",
      json.string(
        "/sessions/"
        <> session
        <> "/history/content?entries="
        <> id
        <> ":"
        <> field,
      ),
    ),
    #("field", json.string(field)),
    #("bytes", json.int(bytes)),
  ])
}

fn encode_part(
  session: String,
  id: String,
  part: Part,
  budget: Int,
) -> #(json.Json, Bool) {
  case part {
    Reference(field, _, bytes) -> #(
      json.object([
        #("kind", json.string("reference")),
        #("reference", reference(session, id, field, bytes)),
      ]),
      False,
    )
    Text(field, text) -> encode_text_part(session, id, field, text, budget)
    Value(field, value) -> {
      let bytes = sdk_http_api.encoded_size(value)
      case bytes <= budget {
        True -> #(
          json.object([
            #("kind", json.string("json")),
            #("field", json.string(field)),
            #("value", value),
          ]),
          True,
        )
        False -> #(
          json.object([
            #("kind", json.string("reference")),
            #("reference", reference(session, id, field, bytes)),
          ]),
          False,
        )
      }
    }
    Trace(field, value) -> {
      let bytes = sdk_http_api.encoded_size(value)
      case bytes <= budget {
        True -> #(
          json.object([#("kind", json.string("trace")), #("trace", value)]),
          True,
        )
        False -> #(
          json.object([
            #("kind", json.string("reference")),
            #("reference", reference(session, id, field, bytes)),
          ]),
          False,
        )
      }
    }
    Image(field, image) -> {
      let #(mime, width, height, bytes) = types.image_meta(image)
      let version = case types.image_data(image) {
        types.StoredData(hash:, ..) -> "?v=" <> hash
        types.InlineData(_) | types.HeldData(_) -> ""
      }
      #(
        json.object([
          #("kind", json.string("image")),
          #(
            "image",
            json.object([
              #("mime_type", json.string(mime)),
              #("width", json.int(width)),
              #("height", json.int(height)),
              #("original_bytes", json.int(bytes)),
              #(
                "reference",
                json.object([
                  #(
                    "url",
                    json.string(
                      "/sessions/"
                      <> session
                      <> "/history/"
                      <> id
                      <> "/"
                      <> field
                      <> version,
                    ),
                  ),
                  #("field", json.string(field)),
                  #("bytes", json.int(bytes)),
                ]),
              ),
            ]),
          ),
        ]),
        False,
      )
    }
  }
}

fn encode_text_part(
  session: String,
  id: String,
  field: String,
  text: String,
  budget: Int,
) -> #(json.Json, Bool) {
  let bytes = string.code_unit_size(text)
  // Escaping cannot shorten UTF-8. An oversized body needs no encoded
  // copy merely to decide that the client must fetch its reference.
  let value = case bytes > budget {
    True -> None
    False -> {
      let value = json.string(text)
      case sdk_http_api.encoded_size(value) <= budget {
        True -> Some(value)
        False -> None
      }
    }
  }
  case value {
    Some(value) -> #(
      json.object([
        #("kind", json.string("text")),
        #("text", value),
      ]),
      True,
    )
    None -> #(
      json.object([
        #("kind", json.string("reference")),
        #("reference", reference(session, id, field, bytes)),
      ]),
      False,
    )
  }
}

pub fn checkpoint(entry: Entry) -> Option(json.Json) {
  use _ <- option.then(case entry.kind {
    "user" -> Some(Nil)
    _ -> None
  })
  option.map(entry.checkpoint, fn(checkpoint) {
    let text =
      list.find_map(entry.parts, fn(part) {
        case part {
          Text(_, text) -> Ok(text)
          _ -> Error(Nil)
        }
      })
      |> result.unwrap("")
    let title = sdk_http_api.scalar_prefix(text, 4096)
    json.object([
      #("position", json.int(entry.position)),
      #("checkpoint_id", json.string(checkpoint)),
      #("title", json.string(title)),
      #("turn_type", json.string(entry.turn_type)),
      #(
        "preview",
        json.object([
          #("text", json.string(sdk_http_api.scalar_prefix(text, 256))),
          #("transcript_count", json.int(1)),
          #("truncated", json.bool(scalars.length(text) > 256)),
        ]),
      ),
    ])
  })
}

fn mail_metadata(letter: mail_value.Letter) -> json.Json {
  json.object([
    #("mail_id", json.string(letter.id)),
    #("sender_session_id", json.nullable(letter.sender, json.string)),
    #("sender_label", json.string(letter.sender_name)),
    #("kind", json.string(mail_value.kind_name(letter.kind))),
    #("external", json.bool(mail_value.is_external(letter.kind))),
    #("answer", json.bool(mail_value.is_answer(letter.kind))),
  ])
}
