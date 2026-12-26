//// A trace's events, projected from typed transcript rows and request
//// records, never by copying a provider's replay object: reasoning, answer
//// text and calls come through `message_content`, and everything else a
//// replay item carries is reported as an omission.

import albedo_clock
import albedo_ext_export/trace_value.{
  type Value, Fixed, Items, Literal, Members, Null, Text,
}
import albedo_model as types
import albedo_sdk/message_content
import albedo_sdk/trace_source
import albedo_sdk/transcript
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// What a trace leaves out, by kind.
pub type Omission {
  EncryptedReasoning
  ProviderOpaque
  Image
  Attachment
  ToolOutputTruncated
  OversizedText
  UndecodableRow
}

pub fn omission_name(omission: Omission) -> String {
  case omission {
    EncryptedReasoning -> "encrypted_reasoning"
    ProviderOpaque -> "provider_opaque"
    Image -> "image"
    Attachment -> "attachment"
    ToolOutputTruncated -> "tool_output_truncated"
    OversizedText -> "oversized_text"
    UndecodableRow -> "undecodable_row"
  }
}

/// One trace row and what it leaves out.
pub type Event {
  Event(value: Value, omissions: List(Omission))
}

fn fixed(key: String, value: Value) -> #(Value, Value) {
  #(Fixed(key), value)
}

fn int_value(value: Int) -> Value {
  Literal(dynamic.int(value))
}

fn optional_int(value: Option(Int)) -> Value {
  case value {
    Some(value) -> int_value(value)
    None -> Null
  }
}

fn time(value: Option(Int)) -> Value {
  case value {
    Some(at) -> Fixed(albedo_clock.format_rfc3339(at))
    None -> Null
  }
}

fn omitted(
  details: List(#(Omission, List(#(Value, Value)))),
) -> List(#(Value, Value)) {
  case details {
    [] -> []
    _ -> [
      fixed(
        "omitted",
        Items(
          list.map(details, fn(detail) {
            Members([fixed("kind", Fixed(omission_name(detail.0))), ..detail.1])
          }),
        ),
      ),
    ]
  }
}

fn event(
  kind: String,
  position: Int,
  at: Option(Int),
  fields: List(#(Value, Value)),
  omissions: List(#(Omission, List(#(Value, Value)))),
) -> Event {
  linked(kind, position, at, [], fields, omissions)
}

fn linked(
  kind: String,
  position: Int,
  at: Option(Int),
  links: List(#(Value, Value)),
  fields: List(#(Value, Value)),
  omissions: List(#(Omission, List(#(Value, Value)))),
) -> Event {
  let value =
    Members(
      list.flatten([
        [
          fixed("type", Fixed(kind)),
          fixed("position", int_value(position)),
          fixed("at", time(at)),
        ],
        links,
        fields,
        omitted(omissions),
      ]),
    )
  Event(value, list.map(omissions, fn(detail) { detail.0 }))
}

/// A row's recorded identities: its turn, its submission, and the provider
/// requests that produced it and first sent it. Each is null when the row
/// predates its recording or names nothing within the export's boundary.
fn links(row: trace_source.Row) -> List(#(Value, Value)) {
  case row {
    trace_source.Undecodable(..) -> []
    trace_source.Row(turn_id:, input_id:, produced_by:, first_sent_by:, ..) -> [
      fixed("turn_id", optional_fixed(turn_id)),
      fixed("input_id", optional_fixed(input_id)),
      fixed("request_id", optional_int(produced_by)),
      fixed("first_sent_by", optional_int(first_sent_by)),
    ]
  }
}

fn optional_fixed(value: Option(String)) -> Value {
  case value {
    Some(value) -> Fixed(value)
    None -> Null
  }
}

/// The events one transcript row becomes, in order, each carrying the
/// row's recorded identities.
pub fn row_events(row: trace_source.Row) -> List(Event) {
  let links = links(row)
  row_events_unlinked(row)
  |> list.map(fn(event) {
    case event.value {
      Members([kind, position, at, ..rest]) ->
        Event(
          Members([kind, position, at, ..list.append(links, rest)]),
          event.omissions,
        )
      _ -> event
    }
  })
}

fn row_events_unlinked(row: trace_source.Row) -> List(Event) {
  case row {
    trace_source.Undecodable(position) -> [
      event("omitted", position, None, [], [#(UndecodableRow, [])]),
    ]
    trace_source.Row(position:, input:, timestamp: at, ..) ->
      case input {
        types.User(text) -> [
          user_event(row, position, at, text, attachments(row)),
        ]
        types.UserImage(text, images) -> [
          user_event(
            row,
            position,
            at,
            text,
            list.append(list.map(images, image_omission), attachments(row)),
          ),
        ]
        types.Assistant(text) -> [
          event("assistant", position, at, [fixed("text", Text(text))], []),
        ]
        types.ToolOutput(call_id, output, images) ->
          tool_result(row, position, at, call_id, output, images)
        types.Replay(item) -> replay_events(row, position, at, item)
      }
  }
}

/// The files attached to a user row: their bytes are never part of a
/// trace, and their names are free text.
fn attachments(
  row: trace_source.Row,
) -> List(#(Omission, List(#(Value, Value)))) {
  case row {
    trace_source.Row(files:, ..) ->
      list.map(files, fn(file) {
        #(Attachment, [
          fixed("name", Text(file.0)),
          fixed("bytes", int_value(file.1)),
        ])
      })
    trace_source.Undecodable(..) -> []
  }
}

fn image_omission(image: types.Image) -> #(Omission, List(#(Value, Value))) {
  let #(mime, width, height, bytes) = types.image_meta(image)
  #(Image, [
    fixed("mime_type", Fixed(mime)),
    fixed("width", int_value(width)),
    fixed("height", int_value(height)),
    fixed("bytes", int_value(bytes)),
  ])
}

fn user_event(
  row: trace_source.Row,
  position: Int,
  at: Option(Int),
  text: String,
  omissions: List(#(Omission, List(#(Value, Value)))),
) -> Event {
  let kind = case row {
    trace_source.Row(kind:, ..) -> kind
    trace_source.Undecodable(..) -> None
  }
  case kind {
    Some(transcript.Note(origin, _)) ->
      event(
        "note",
        position,
        at,
        [fixed("origin", Fixed(origin)), fixed("text", Text(text))],
        omissions,
      )
    Some(transcript.Notice) ->
      event(
        "note",
        position,
        at,
        [fixed("origin", Fixed("notice")), fixed("text", Text(text))],
        omissions,
      )
    Some(transcript.Letter) ->
      event(
        "user",
        position,
        at,
        [fixed("source", Fixed("letter")), fixed("text", Text(text))],
        omissions,
      )
    Some(transcript.Activation(line, _)) ->
      event(
        "user",
        position,
        at,
        [
          fixed("source", Fixed("activation")),
          fixed("line", Text(line)),
          fixed("text", Text(text)),
        ],
        omissions,
      )
    Some(transcript.Scheduled(..)) ->
      event(
        "user",
        position,
        at,
        [fixed("source", Fixed("scheduled")), fixed("text", Text(text))],
        omissions,
      )
    Some(transcript.Said(_)) | None ->
      event(
        "user",
        position,
        at,
        [fixed("source", Fixed("said")), fixed("text", Text(text))],
        omissions,
      )
  }
}

fn tool_result(
  row: trace_source.Row,
  position: Int,
  at: Option(Int),
  call_id: String,
  output: String,
  images: List(types.Image),
) -> List(Event) {
  let #(title, failed) = case row {
    trace_source.Row(tool_title:, tool_failed:, ..) -> #(
      tool_title,
      tool_failed,
    )
    trace_source.Undecodable(..) -> #(None, False)
  }
  let parsed = trace_value.structured(output)
  let truncated = case parsed {
    Some(Members(members)) ->
      list.any(members, fn(member) {
        case member {
          #(Text("truncated"), Literal(flag)) ->
            decode.run(flag, decode.bool) == Ok(True)
          _ -> False
        }
      })
    _ -> False
  }
  let body = case parsed {
    Some(value) -> fixed("result", value)
    None -> fixed("result_text", Text(output))
  }
  let title = case title {
    Some(title) -> [fixed("title", Text(title))]
    None -> []
  }
  let omissions =
    list.append(
      case truncated {
        True -> [#(ToolOutputTruncated, [])]
        False -> []
      },
      list.map(images, image_omission),
    )
  [
    event(
      "tool_result",
      position,
      at,
      list.flatten([
        [fixed("call_id", Fixed(call_id)), fixed("failed", bool(failed))],
        title,
        [body],
      ]),
      omissions,
    ),
  ]
}

fn bool(value: Bool) -> Value {
  Literal(dynamic.bool(value))
}

fn replay_events(
  row: trace_source.Row,
  position: Int,
  at: Option(Int),
  item: types.ReplayItem,
) -> List(Event) {
  let #(thought_ms, phase) = case row {
    trace_source.Row(thought_ms:, phase:, ..) -> #(thought_ms, phase)
    trace_source.Undecodable(..) -> #(None, None)
  }
  let omissions =
    list.append(
      case encrypted(types.replay_value(item), 0) {
        True -> [#(EncryptedReasoning, [])]
        False -> []
      },
      case unprojected(item) {
        Some(kind) -> [#(ProviderOpaque, [fixed("item_type", item_type(kind))])]
        None -> []
      },
    )
  let events =
    list.flatten([
      text_event("thinking", position, at, message_content.thinking_text(item), [
        fixed("thought_ms", optional_int(thought_ms)),
      ]),
      list.map(message_content.calls(types.Replay(item)), call_event(
        _,
        position,
        at,
      )),
      text_event("assistant", position, at, message_content.output_text(item), [
        fixed("phase", option.map(phase, Fixed) |> option.unwrap(Null)),
      ]),
    ])
  case events, omissions {
    _, [] -> events
    [], _ -> [event("omitted", position, at, [], omissions)]
    // The row's omissions travel on its first event.
    [first, ..rest], _ -> [attach(first, omissions), ..rest]
  }
}

/// One event of `kind` for `text`, or none when it is empty.
fn text_event(
  kind: String,
  position: Int,
  at: Option(Int),
  text: String,
  members: List(#(Value, Value)),
) -> List(Event) {
  use <- bool.guard(text == "", [])
  [event(kind, position, at, [fixed("text", Text(text)), ..members], [])]
}

fn call_event(call: types.ToolCall, position: Int, at: Option(Int)) -> Event {
  let arguments = case trace_value.structured(call.arguments) {
    Some(value) -> fixed("arguments", value)
    None -> fixed("arguments_text", Text(call.arguments))
  }
  let members = [
    fixed("call_id", Fixed(call.id)),
    fixed("name", tool_name(call.name)),
    arguments,
  ]
  event("tool_call", position, at, members, [])
}

fn attach(
  event: Event,
  omissions: List(#(Omission, List(#(Value, Value)))),
) -> Event {
  case event.value {
    Members(members) ->
      Event(
        Members(list.append(members, omitted(omissions))),
        list.append(
          event.omissions,
          list.map(omissions, fn(detail) { detail.0 }),
        ),
      )
    _ -> event
  }
}

/// Fields that hold signed, encrypted or redacted reasoning, which a trace
/// never copies.
const opaque_fields = [
  "encrypted_content", "signature", "thought_signature", "thoughtSignature",
  "redactedContent", "redacted_thinking",
]

fn encrypted(value: Dynamic, depth: Int) -> Bool {
  use <- bool.guard(depth > 8, False)
  case decode.run(value, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) ->
      dict.to_list(fields)
      |> list.any(fn(field) {
        let #(name, inner) = field
        list.contains(opaque_fields, name)
        && decode.run(inner, decode.string) != Ok("")
        || name == "type"
        && decode.run(inner, decode.string) == Ok("redacted_thinking")
        || name == "data"
        && result.is_ok(decode.run(inner, decode.string))
        || encrypted(inner, depth + 1)
      })
    Error(_) ->
      decode.run(value, decode.list(decode.dynamic))
      |> result.unwrap([])
      |> list.any(encrypted(_, depth + 1))
  }
}

/// Responses item types the trace names as they are; any other type a
/// provider sends is free text.
const item_types = [
  "web_search_call", "file_search_call", "computer_call", "computer_call_output",
  "code_interpreter_call", "image_generation_call", "local_shell_call",
  "local_shell_call_output", "mcp_call", "mcp_list_tools",
  "mcp_approval_request", "mcp_approval_response", "custom_tool_call",
  "custom_tool_call_output", "function_call_output", "compaction",
  "item_reference", "unknown",
]

fn item_type(kind: String) -> Value {
  use <- bool.guard(list.contains(item_types, kind), Fixed(kind))
  Text(kind)
}

/// A tool name as the trace's structure when it is an identifier a tool
/// registry would give, and as free text otherwise.
fn tool_name(name: String) -> Value {
  let identifier =
    name != ""
    && string.code_unit_size(name) <= 64
    && list.all(string.to_graphemes(name), string.contains(identifiers, _))
  use <- bool.guard(!identifier, Text(name))
  Fixed(name)
}

const identifiers =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_."

/// The type of a Responses item the trace does not project: anything but a
/// message, reasoning, or a function call.
fn unprojected(item: types.ReplayItem) -> Option(String) {
  case types.replay_protocol(item) {
    types.ChatCompletions -> None
    types.Responses ->
      case
        types.inspect_item(
          item,
          decode.field("type", decode.string, decode.success),
        )
      {
        Ok("message") | Ok("reasoning") | Ok("function_call") -> None
        Ok(kind) -> Some(kind)
        Error(_) -> Some("unknown")
      }
  }
}

/// The event one provider request becomes.
pub fn request_event(request: trace_source.Request) -> Event {
  let usage =
    Members([
      fixed("input_tokens", optional_int(request.input_tokens)),
      fixed("cached_input_tokens", optional_int(request.cached_input_tokens)),
      fixed(
        "cache_creation_tokens",
        optional_int(request.cache_creation_tokens),
      ),
      fixed("output_tokens", optional_int(request.output_tokens)),
      fixed("reasoning_tokens", optional_int(request.reasoning_tokens)),
      fixed("total_tokens", optional_int(request.total_tokens)),
    ])
  let value =
    Members([
      fixed("type", Fixed("request")),
      fixed("request_id", int_value(request.id)),
      fixed("position", optional_int(request.position)),
      fixed("kind", Fixed(request.kind)),
      fixed("profile", Text(request.profile)),
      fixed("provider", Text(request.provider)),
      fixed("model", Text(request.model)),
      fixed("effort", case request.effort {
        Some(effort) -> Fixed(effort)
        None -> Null
      }),
      fixed(
        "started_at",
        Fixed(albedo_clock.format_rfc3339(request.started_ms)),
      ),
      fixed(
        "finished_at",
        Fixed(albedo_clock.format_rfc3339(request.finished_ms)),
      ),
      fixed("outcome", Fixed(request.outcome)),
      fixed("status", optional_int(request.status)),
      fixed("usage", usage),
    ])
  Event(value, [])
}

/// Replaces every free-text string longer than `text_limit` bytes with
/// null, adding an `oversized_text` omission naming its path.
pub fn bound(event: Event) -> Event {
  let #(value, paths) = trace_value.bound(event.value)
  case paths {
    [] -> event
    _ -> {
      let details =
        list.map(paths, fn(path) {
          #(OversizedText, [fixed("path", Fixed(path))])
        })
      attach(Event(value, event.omissions), details)
    }
  }
}
