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
import albedo_wire/sessions as wire
import albedo_wire_router as router
import gleam/dynamic.{type Dynamic}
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
  Document(field: String, value: json.Json)
  Image(field: String, image: types.Image)
  Trace(field: String, trace: Dynamic)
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
    [
      Document(
        "shell_command",
        wire.encode_shell_command(shell_commands.to_wire(command)),
      ),
    ],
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
  traces: List(#(String, Dynamic)),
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
          Document("source_image", json.string(fit.source)),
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
      True -> [Document("speaker", json.string(ownership.speaker)), ..parts]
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
  traces: List(#(String, Dynamic)),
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
    [Document("result", json.string(text)), ..arguments]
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
                [
                  Document(
                    "arguments",
                    transcript.argument_json(call.arguments),
                  ),
                ],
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
        Some(origin) -> [Document("origin", json.string(origin))]
        None -> []
      }
      // a user's slash activation reads as its command; the prompt
      // it submitted names the skill it loaded
      let metadata = case kind, ownership.kind {
        "user", Some(transcript.Activation(_, load)) -> [
          Document("skill", skills.load_json(load)),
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
          Document("arguments", transcript.argument_json(arguments)),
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

pub fn to_wire(
  session_id: String,
  entry: Entry,
  byte_budget: Int,
) -> Result(wire.HistoryEntry, String) {
  use kind <- result.try(
    wire.history_entry_kind_from_string(entry.kind)
    |> result.replace_error("unknown history entry kind"),
  )
  use turn_type <- result.try(
    wire.history_entry_turn_type_from_string(entry.turn_type)
    |> result.replace_error("unknown history turn type"),
  )
  let content =
    list.map(entry.parts, content_part(
      session_id,
      entry.id,
      _,
      byte_budget / int.max(1, list.length(entry.parts)),
    ))
  Ok(
    wire.HistoryEntry(
      id: entry.id,
      position: entry.position,
      kind:,
      turn_type: Some(turn_type),
      mail: Some(option.then(entry.letter, mail_metadata)),
      turn_id: entry.turn_id,
      input_id: entry.input_id,
      created_at: option.map(entry.timestamp, albedo_clock.format_rfc3339),
      content: list.map(content, fn(part) { part.0 }),
      checkpoint_id: entry.checkpoint,
      content_complete: list.all(content, fn(part) { part.1 }),
      tool: option.map(entry.tool, fn(call) {
        wire.HistoryEntryTool(
          name: call.name,
          status: case entry.tool_status {
            ToolRunning -> wire.HistoryEntryToolStatusRunning
            ToolCompleted -> wire.HistoryEntryToolStatusCompleted
            ToolFailed -> wire.HistoryEntryToolStatusFailed
          },
          started_at: Some(option.map(
            entry.tool_started_at,
            albedo_clock.format_rfc3339,
          )),
          tool_call_id: call.id,
          progress_call_id: entry.progress_call_id,
          title: Some(option.or(entry.tool_title, progress.call_title(call))),
        )
      }),
      thinking_duration_ms: Some(entry.thinking_ms),
      phase: option.then(entry.phase, fn(phase) {
        wire.history_entry_phase_from_string(phase) |> option.from_result
      }),
      files: case entry.files {
        [] -> None
        files ->
          Some(
            list.map(files, fn(file) {
              wire.FileAttachment(name: file.name, size: file.bytes)
            }),
          )
      },
    ),
  )
}

fn reference(
  session: String,
  id: String,
  field: String,
  bytes: Int,
) -> #(wire.HistoryEntryContentItem, Bool) {
  let link =
    wire.ContentReference(
      url: router.path(router.GetHistoryContentBatch(session))
        <> "?entries="
        <> id
        <> ":"
        <> field,
      field:,
      bytes:,
    )
  #(wire.HistoryEntryContentItemReference(wire.ReferenceContent(link)), False)
}

fn content_part(
  session: String,
  id: String,
  part: Part,
  budget: Int,
) -> #(wire.HistoryEntryContentItem, Bool) {
  case part {
    Reference(field, _, bytes) -> reference(session, id, field, bytes)
    Text(field, text) -> {
      let bytes = string.code_unit_size(text)
      // Escaping cannot shorten UTF-8. Avoid copying an oversized body
      // merely to decide that the client must fetch its reference.
      case
        bytes > budget || sdk_http_api.encoded_size(json.string(text)) > budget
      {
        True -> reference(session, id, field, bytes)
        False -> #(
          wire.HistoryEntryContentItemText(wire.TextContent(text)),
          True,
        )
      }
    }
    Document(field, value) -> {
      // Count the exact JSON the content endpoint serves.
      let bytes = sdk_http_api.encoded_size(value)
      case bytes <= budget {
        True -> #(
          wire.HistoryEntryContentItemJson(wire.JSONContent(field, value)),
          True,
        )
        False -> reference(session, id, field, bytes)
      }
    }
    Trace(field, value) -> trace_part(session, id, field, value, budget)
    Image(field, image) -> image_part(session, id, field, image)
  }
}

fn trace_part(
  session: String,
  id: String,
  field: String,
  value: Dynamic,
  budget: Int,
) -> #(wire.HistoryEntryContentItem, Bool) {
  let bytes = sdk_http_api.encoded_size(types.encode_value(value))
  case bytes <= budget {
    False -> reference(session, id, field, bytes)
    True ->
      case decode.run(value, wire.tool_trace_decoder()) {
        Ok(trace) -> #(
          wire.HistoryEntryContentItemTrace(wire.TraceContent(trace)),
          True,
        )
        // An older journal may lack fields required by today's trace.
        // Its exact value is still available through the content read.
        Error(_) -> reference(session, id, field, bytes)
      }
  }
}

fn image_part(
  session: String,
  id: String,
  field: String,
  image: types.Image,
) -> #(wire.HistoryEntryContentItem, Bool) {
  let #(mime, width, height, bytes) = types.image_meta(image)
  let version = case types.image_data(image) {
    types.StoredData(hash:, ..) -> "?v=" <> hash
    types.InlineData(_) | types.HeldData(_) -> ""
  }
  let metadata =
    wire.ImageMetadata(
      mime_type: mime,
      width:,
      height:,
      original_bytes: bytes,
      reference: wire.ContentReference(
        url: router.path(router.GetHistoryImage(session, id, field)) <> version,
        field:,
        bytes:,
      ),
    )
  #(wire.HistoryEntryContentItemImage(wire.ImageContent(metadata)), False)
}

pub fn checkpoint(entry: Entry) -> Option(wire.Checkpoint) {
  use _ <- option.then(case entry.kind {
    "user" -> Some(Nil)
    _ -> None
  })
  use turn_type <- option.then(
    wire.checkpoint_turn_type_from_string(entry.turn_type) |> option.from_result,
  )
  use checkpoint <- option.map(entry.checkpoint)
  let text =
    list.find_map(entry.parts, fn(part) {
      case part {
        Text(_, text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap("")
  wire.Checkpoint(
    position: entry.position,
    checkpoint_id: checkpoint,
    title: sdk_http_api.scalar_prefix(text, 4096),
    turn_type:,
    preview: wire.Preview(
      text: sdk_http_api.scalar_prefix(text, 256),
      transcript_count: 1,
      truncated: scalars.length(text) > 256,
    ),
  )
}

fn mail_metadata(letter: mail_value.Letter) -> Option(wire.HistoryMail) {
  use kind <- option.map(
    wire.history_mail_kind_from_string(mail_value.kind_name(letter.kind))
    |> option.from_result,
  )
  wire.HistoryMail(
    mail_id: letter.id,
    sender_session_id: letter.sender,
    sender_label: letter.sender_name,
    kind:,
    external: mail_value.is_external(letter.kind),
    answer: mail_value.is_answer(letter.kind),
  )
}
