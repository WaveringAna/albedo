import albedo_bytes/scalars
import albedo_clock
import albedo_model as types
import albedo_sdk/message_content
import albedo_sdk/note
import albedo_sdk/skills/catalog.{type Load, Load} as skills
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A durable transcript item and the daemon time when it was accepted.
/// Legacy rows have no timestamp; unknown time is never reconstructed.
/// `thought_ms` is how long the model thought before a response, kept on its
/// first item that shows the thinking. `phase` labels completed assistant text.
pub type Entry {
  Entry(
    input: types.Input,
    timestamp: Option(Int),
    provider: Option(String),
    thought_ms: Option(Int),
    source: Option(SourceRef),
    phase: Option(String),
    stamped: Bool,
  )
}

/// The timestamp this entry displays inside a model request. Rows written
/// before stamping stay unstamped (`None`) so upgrading never mutates earlier
/// prefixes or invalidates existing caches.
pub fn model_timestamp(entry: Entry) -> Option(Int) {
  use <- bool.guard(when: !entry.stamped, return: None)
  entry.timestamp
}

/// A durable position in one session's append-only transcript. Forks copy
/// payloads into new rows, so their references belong to the new session.
pub type SourceRef {
  SourceRef(session: String, seq: Int)
}

pub type SourcedEntry {
  SourcedEntry(source: SourceRef, entry: Entry)
}

/// A transcript row that swaps every earlier image whose payload hashes to
/// `source` for `image`, a copy scaled to a provider's edge. Readers that
/// only show rows see `note`, a user note that tells the model about it.
pub type ImageFit {
  ImageFit(note: String, source: String, image: types.Image)
}

/// What a user-role transcript row is, recorded when the row is written. A
/// reader decides from it, never from the text the model reads.
pub type Kind {
  /// Words a person or an agent said. `shown` is what people read when it
  /// differs from the model's text: the line a skill activation was typed as,
  /// or the message without the note appended to it.
  Said(shown: Option(String))
  /// A scheduled prompt with its user-visible text.
  Scheduled(shown: String)
  /// The kernel's notice. It steers the model and shows nothing.
  Notice
  /// A note from the daemon or an extension; `body` is what people read.
  Note(origin: String, body: String)
  /// A letter, event or webhook delivery from another agent or outside.
  Letter
  /// A person's slash activation of a skill: `line` is what they typed, and
  /// the model reads the activation's instructions instead.
  Activation(line: String, skill: Load)
}

/// A note from `origin`: the input the model reads, wrapped in its tag, and
/// the kind of row that records it.
pub fn note_row(origin: String, body: String) -> #(types.Input, Kind) {
  #(types.User(note.wrap(origin, body)), Note(origin, body))
}

/// The kind `kind` is stored as.
pub fn kind_json(kind: Kind) -> String {
  case kind {
    Said(shown) ->
      json.object([
        #("kind", json.string("said")),
        #("shown", json.nullable(shown, json.string)),
      ])
    Scheduled(shown) ->
      json.object([
        #("kind", json.string("scheduled")),
        #("shown", json.string(shown)),
      ])
    Notice -> json.object([#("kind", json.string("notice"))])
    Note(origin, body) ->
      json.object([
        #("kind", json.string("note")),
        #("origin", json.string(origin)),
        #("body", json.string(body)),
      ])
    Letter -> json.object([#("kind", json.string("letter"))])
    Activation(line, skill) ->
      json.object([
        #("kind", json.string("activation")),
        #("line", json.string(line)),
        #("skill", skills.load_json(skill)),
      ])
  }
  |> json.to_string
}

/// The kind stored as `text`, or `Error(Nil)` for text this daemon did not
/// write.
pub fn parse_kind(text: String) -> Result(Kind, Nil) {
  json.parse(text, kind_decoder()) |> result.replace_error(Nil)
}

fn kind_decoder() -> decode.Decoder(Kind) {
  use kind <- decode.field("kind", decode.string)
  case kind {
    "said" -> {
      use shown <- decode.optional_field(
        "shown",
        None,
        decode.optional(decode.string),
      )
      decode.success(Said(shown))
    }
    "scheduled" -> {
      use shown <- decode.field("shown", decode.string)
      decode.success(Scheduled(shown))
    }
    "notice" -> decode.success(Notice)
    "note" -> {
      use origin <- decode.field("origin", decode.string)
      use body <- decode.field("body", decode.string)
      decode.success(Note(origin, body))
    }
    "letter" -> decode.success(Letter)
    "activation" -> {
      use line <- decode.field("line", decode.string)
      use skill <- decode.field("skill", {
        use name <- decode.field("name", decode.string)
        use scope <- decode.field("scope", decode.string)
        use source <- decode.field("source", decode.string)
        decode.success(Load(
          name,
          skills.parse_scope(scope) |> result.unwrap(skills.User),
          source,
        ))
      })
      decode.success(Activation(line, skill))
    }
    _ -> decode.failure(Said(None), "Kind")
  }
}

/// Compaction boundaries include daemon notes, mail, and image fit notes.
pub fn row_class(input: types.Input) -> String {
  case input {
    types.User(_) | types.UserImage(_, _) -> "user"
    _ -> "other"
  }
}

/// Model arguments may be incomplete JSON. History exposes invalid arguments
/// as a string; valid values use the same encoding for facets and exact content.
pub fn argument_json(raw: String) -> json.Json {
  json.parse(raw, decode.dynamic)
  |> result.map(types.encode_value)
  |> result.unwrap(json.string(raw))
}

/// Captured append boundary shared by metadata and range reads.
pub type Snapshot {
  Snapshot(session: String, upper: Int, continuation_upper: Int)
}

/// User-row coverage measured against one captured boundary.
/// `covered_user` is the newest user row at or before the covered one.
pub type SourceStats {
  SourceStats(covered_user: Option(Int), uncovered: Bool, uncovered_users: Int)
}

/// Continue a bounded chronological scan, or stop before its next page.
pub type FoldStep(a) {
  Continue(a)
  Stop(a)
}

/// One original upload, or the position from which a bounded scan can resume.
pub type UploadedImage {
  ImageFound(types.Image)
  ImageBefore(Int)
}

/// Format `input` with its durable timestamp for a model request. Assistant
/// and native replay items stay untouched so models do not echo timestamps or
/// invalidate provider signatures; legacy rows without a timestamp stay as-is.
pub fn stamp(input: types.Input, at: Option(Int)) -> types.Input {
  case at, input {
    None, _ | _, types.Assistant(_) | _, types.Replay(_) -> input
    Some(milliseconds), types.User(text) ->
      types.User(stamp_line(milliseconds) <> "\n" <> text)
    Some(milliseconds), types.UserImage(text, images) ->
      types.UserImage(stamp_line(milliseconds) <> "\n" <> text, images)
    Some(milliseconds), types.ToolOutput(id, "", images) ->
      types.ToolOutput(id, stamp_line(milliseconds), images)
    Some(milliseconds), types.ToolOutput(id, output, images) ->
      types.ToolOutput(id, stamp_line(milliseconds) <> "\n" <> output, images)
  }
}

/// The UTC time, then the daemon machine's local time where it differs, so a
/// relative date such as "tomorrow" resolves against the person's day:
/// `[2026-12-01T04:43:02Z · Mon Nov 30 2026, 11:43pm UTC-5]`.
fn stamp_line(milliseconds: Int) -> String {
  let local = case albedo_clock.local_parts(milliseconds).offset_minutes {
    0 -> ""
    _ -> " · " <> albedo_clock.local_text(milliseconds)
  }
  "[" <> albedo_clock.utc_iso(milliseconds) <> local <> "]"
}

type Bound {
  Unlimited
  Bound(limit: Int, suffix: String)
}

type ImageListStyle {
  UserHeader(prefix: String, suffix: String)
  Lines(before: String, after: String)
  Spaced
}

type ReplayStyle {
  SummaryReplay
  RetrievalReplay
  ArchiveReplay
  SourceReplay
}

/// Text formatting options for rendering durable transcript inputs.
pub opaque type Format {
  Format(
    user_prefix: String,
    assistant_prefix: String,
    tool_prefix: String,
    tool_middle: String,
    tool_id_limit: Bound,
    message_limit: Bound,
    output_limit: Bound,
    user_images: ImageListStyle,
    tool_images: ImageListStyle,
    render_image: fn(types.Image) -> String,
    args_limit: Bound,
    call_args_limit: Bound,
    replay: ReplayStyle,
  )
}

const summary_truncation = "\n[remainder omitted from compaction summary input]"

const archive_truncation = " [+truncated]"

const summary_text_limit = 64_000

const summary_output_limit = 16_000

const archive_args_bytes = 8192

const archive_tool_id_chars = 80

/// Format used when rendering evicted history for compaction summaries.
pub fn summary_format() -> Format {
  Format(
    user_prefix: "[user]\n",
    assistant_prefix: "[assistant]\n",
    tool_prefix: "[tool output ",
    tool_middle: "]\n",
    tool_id_limit: Unlimited,
    message_limit: Bound(summary_text_limit, summary_truncation),
    output_limit: Bound(summary_output_limit, summary_truncation),
    user_images: UserHeader("[user with ", "; binary omitted]\n"),
    tool_images: Lines("\n[", "; binary omitted]"),
    render_image: describe_image,
    args_limit: Unlimited,
    call_args_limit: Bound(summary_output_limit, summary_truncation),
    replay: SummaryReplay,
  )
}

/// Format used by retrieval tools (`transcript.read`, `transcript.grep`,
/// `lcm.expand`, `lcm.grep`) and the full-text trigram index.
pub fn retrieval_format() -> Format {
  Format(
    user_prefix: "[user]\n",
    assistant_prefix: "[assistant]\n",
    tool_prefix: "[tool ",
    tool_middle: "]\n",
    tool_id_limit: Unlimited,
    message_limit: Unlimited,
    output_limit: Unlimited,
    user_images: UserHeader("[user with ", "]\n"),
    tool_images: Lines("\n[", "]"),
    render_image: image_description,
    args_limit: Unlimited,
    call_args_limit: Unlimited,
    replay: RetrievalReplay,
  )
}

/// Compact single-stream archive format used when serializing history into
/// rendered frames.
pub fn archive_format(
  message_chars: Int,
  result_chars: Int,
  call_args_chars: Int,
) -> Format {
  Format(
    user_prefix: "¶user: ",
    assistant_prefix: "¶ai: ",
    tool_prefix: "¶out ",
    tool_middle: ": ",
    tool_id_limit: Bound(archive_tool_id_chars, archive_truncation),
    message_limit: Bound(message_chars, archive_truncation),
    output_limit: Bound(result_chars, archive_truncation),
    user_images: Spaced,
    tool_images: Spaced,
    render_image: archive_image,
    args_limit: Bound(archive_args_bytes, archive_truncation),
    call_args_limit: Bound(call_args_chars, archive_truncation),
    replay: ArchiveReplay,
  )
}

/// Verbatim fallback format for LCM when the summarizer returns empty twice.
pub fn source_format() -> Format {
  Format(
    user_prefix: "[user] ",
    assistant_prefix: "[assistant] ",
    tool_prefix: "[tool output ",
    tool_middle: "] ",
    tool_id_limit: Unlimited,
    message_limit: Unlimited,
    output_limit: Unlimited,
    user_images: Lines("\n[", "; binary omitted]"),
    tool_images: Lines("\n[", "; binary omitted]"),
    render_image: describe_image,
    args_limit: Unlimited,
    call_args_limit: Unlimited,
    replay: SourceReplay,
  )
}

/// Format one `types.Input` according to `format`.
pub fn format_input(input: types.Input, format: Format) -> String {
  case input {
    types.User(text) -> format.user_prefix <> bound(text, format.message_limit)
    types.UserImage(text, images) -> render_user_image(text, images, format)
    types.Assistant(text) ->
      format.assistant_prefix <> bound(text, format.message_limit)
    types.ToolOutput(id, output, images) ->
      format.tool_prefix
      <> bound(id, format.tool_id_limit)
      <> format.tool_middle
      <> bound(output, format.output_limit)
      <> append_images(images, format.tool_images, format.render_image)
    types.Replay(item) -> format_replay(item, format)
  }
}

/// A line for each picture or clip naming what it was, for text that stands
/// in for the media.
pub fn media_notes(images: List(types.Image)) -> String {
  append_images(images, Lines("\n[", "; binary omitted]"), describe_image)
}

fn render_user_image(
  text: String,
  images: List(types.Image),
  format: Format,
) -> String {
  let body = bound(text, format.message_limit)
  case format.user_images {
    UserHeader(prefix, suffix) ->
      prefix
      <> string.join(list.map(images, format.render_image), ", ")
      <> suffix
      <> body
    Lines(..) | Spaced ->
      format.user_prefix
      <> body
      <> append_images(images, format.user_images, format.render_image)
  }
}

fn append_images(
  images: List(types.Image),
  style: ImageListStyle,
  render: fn(types.Image) -> String,
) -> String {
  case images, style {
    [], _ -> ""
    _, Spaced -> " " <> string.join(list.map(images, render), " ")
    _, Lines(before, after) ->
      string.concat(
        list.map(images, fn(image) { before <> render(image) <> after }),
      )
    _, UserHeader(prefix, suffix) ->
      prefix <> string.join(list.map(images, render), ", ") <> suffix
  }
}

fn format_replay(item: types.ReplayItem, format: Format) -> String {
  case format.replay {
    SummaryReplay -> format_summary_replay(item, format)
    RetrievalReplay -> format_retrieval_replay(item)
    ArchiveReplay -> format_archive_replay(item, format)
    SourceReplay -> format_source_replay(item)
  }
}

fn format_summary_replay(item: types.ReplayItem, format: Format) -> String {
  case message_content.replay_parts(item) {
    Ok(parts) ->
      [
        case message_content.summary_thinking_text(item) {
          "" -> []
          thinking -> [
            "[assistant thinking]\n" <> bound(thinking, format.message_limit),
          ]
        },
        case parts.text {
          "" -> []
          text -> ["[assistant]\n" <> bound(text, format.message_limit)]
        },
        list.map(parts.calls, fn(call) {
          "[assistant call "
          <> call.name
          <> "]\n"
          <> bound(call.arguments, format.call_args_limit)
        }),
      ]
      |> list.flatten
      |> string.join("\n")
    Error(Nil) ->
      "[assistant provider item]\n"
      <> bound(json.to_string(types.replay_json(item)), format.output_limit)
  }
}

/// Text and calls are read apart, so a malformed field beside one never
/// hides the other.
fn format_retrieval_replay(item: types.ReplayItem) -> String {
  let text = case message_content.output_text(item) {
    "" -> []
    text -> [text]
  }
  let calls =
    list.map(message_content.calls(types.Replay(item)), fn(call) {
      "[call " <> call.name <> "]\n" <> block_scalar_args(call.arguments)
    })
  let body = case list.append(text, calls) {
    [] ->
      "(provider data only, "
      <> int.to_string(types.replay_bytes(item))
      <> " bytes)"
    sections -> string.join(sections, "\n\n")
  }
  "[assistant]\n" <> body
}

/// Snapcompact's archive line for a provider item, read by the stricter
/// `message_content.assistant_parts` so rows archived before the formats
/// were shared keep the same bytes.
fn format_archive_replay(item: types.ReplayItem, format: Format) -> String {
  let protocol = types.replay_protocol(item)
  case message_content.assistant_parts(item) {
    Ok(#("", [])) if protocol == types.Responses -> ""
    Ok(#(text, calls)) -> {
      let head = case text {
        "" -> "¶ai:"
        text -> "¶ai: " <> bound(text, format.message_limit)
      }
      let calls =
        list.map(calls, fn(call) {
          "  → "
          <> call.name
          <> "("
          <> bound(
            inline_args(bound(call.arguments, format.args_limit)),
            format.call_args_limit,
          )
          <> ")"
        })
      string.join([head, ..calls], "\n")
    }
    Error(Nil) ->
      "¶turn: "
      <> bound(json.to_string(types.replay_json(item)), format.message_limit)
  }
}

fn format_source_replay(item: types.ReplayItem) -> String {
  case message_content.replay_parts(item) {
    Ok(message_content.ReplayParts(text: "", calls: [], ..)) -> ""
    Ok(parts) -> {
      let calls =
        list.map(parts.calls, fn(call) {
          "[call " <> call.name <> "]\n" <> block_scalar_args(call.arguments)
        })
      case parts.text, calls {
        "", _ -> "[assistant]\n" <> string.join(calls, "\n\n")
        text, [] -> "[assistant] " <> text
        text, _ ->
          "[assistant] " <> text <> "\n\n" <> string.join(calls, "\n\n")
      }
    }
    Error(Nil) ->
      "[assistant provider item]\n" <> json.to_string(types.replay_json(item))
  }
}

fn block_scalar_args(arguments: String) -> String {
  let scalar =
    decode.one_of(decode.string, [
      decode.map(decode.int, int.to_string),
      decode.map(decode.float, float.to_string),
      decode.map(decode.bool, fn(flag) {
        case flag {
          True -> "true"
          False -> "false"
        }
      }),
    ])
  case json.parse(arguments, decode.dict(decode.string, scalar)) {
    Ok(fields) ->
      dict.to_list(fields)
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.map(fn(field) {
        case string.contains(field.1, "\n") {
          True -> field.0 <> ":\n" <> field.1
          False -> field.0 <> ": " <> field.1
        }
      })
      |> string.join("\n")
    Error(_) -> arguments
  }
}

fn inline_args(arguments: String) -> String {
  case json.parse(arguments, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) ->
      case dict.is_empty(fields) {
        True -> arguments
        False -> format_inline_fields(fields)
      }
    Error(_) -> arguments
  }
}

fn format_inline_fields(fields: Dict(String, Dynamic)) -> String {
  fields
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.map(fn(pair) {
    let value = case decode.run(pair.1, decode.string) {
      Ok(text) -> text
      Error(_) -> pair.1 |> types.encode_value |> json.to_string
    }
    pair.0 <> " = " <> value
  })
  |> string.join(", ")
}

fn describe_image(image: types.Image) -> String {
  let #(mime, width, height, bytes) = types.image_meta(image)
  case types.media_kind(image) {
    types.Picture ->
      "image "
      <> mime
      <> " "
      <> int.to_string(width)
      <> "x"
      <> int.to_string(height)
    _ -> "clip " <> mime
  }
  <> ", "
  <> int.to_string(bytes)
  <> " bytes"
}

fn image_description(image: types.Image) -> String {
  let #(mime, width, height, _) = types.image_meta(image)
  mime
  <> case types.media_kind(image) {
    types.Picture -> " " <> int.to_string(width) <> "x" <> int.to_string(height)
    _ -> " clip"
  }
  <> " #"
  <> scalars.take(types.image_identity(image), 8)
}

fn archive_image(image: types.Image) -> String {
  let #(mime, width, height, _) = types.image_meta(image)
  let hash = scalars.take(types.image_identity(image), 8)
  case types.media_kind(image) {
    types.Picture ->
      "[image "
      <> hash
      <> " "
      <> int.to_string(width)
      <> "x"
      <> int.to_string(height)
      <> "]"
    _ -> "[clip " <> hash <> " " <> mime <> "]"
  }
}

fn bound(text: String, limit: Bound) -> String {
  case limit {
    Unlimited -> text
    Bound(max, suffix) ->
      case scalars.length(text) > max {
        True -> scalars.take(text, max) <> suffix
        False -> text
      }
  }
}
