//// Bounded, read-only observations of an already prepared provider request.
//// This module never prepares history, invokes tools, or calls a provider.

import albedo/records/usage/usage
import albedo_bytes/scalars
import albedo_model as types
import albedo_model/size
import albedo_openai/request as provider_request
import albedo_sdk/compaction as context_size
import albedo_sdk/message_content as events
import albedo_wire/sessions as wire_sessions
import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const page_characters = 8000

const preview_characters = 180

type InspectionEntry {
  UserText(text: String, scalars: Int)
  UserImageText(text: String, images: List(ImageMetadata), scalars: Int)
  AssistantText(text: String, scalars: Int)
  ToolResult(
    id: String,
    output: String,
    images: List(ImageMetadata),
    scalars: Int,
  )
  ReplayMarker
}

type ImageMetadata {
  ImageMetadata(mime: String, width: Int, height: Int, decoded_bytes: Int)
}

pub type SectionKind {
  Instructions
  History
  Tools
  Other
}

pub type Section {
  Section(
    id: String,
    label: String,
    kind: SectionKind,
    source: String,
    item_count: Int,
    byte_count: Int,
    page_count: fn() -> Int,
    preview_prefix: fn(Int) -> #(String, Bool),
    /// Rendered only when an inspector asks for a page. A snapshot is taken for
    /// every model step and kept by the session, so an eager render would copy
    /// the whole prepared history into a string that is almost never read.
    content: fn() -> String,
    omitted: Option(String),
  )
}

pub type CompactionStatus {
  NotConfigured
  NotNeeded
  Compacted
  Unknown
}

pub type Compaction {
  Compaction(
    strategy: Option(String),
    status: CompactionStatus,
    source: Option(String),
    trigger_tokens: Option(Int),
    input_limit_tokens: Option(Int),
    total: Option(size.Total),
    provider_input_tokens: Option(Int),
    provider_cached_input_tokens: Option(Int),
    before_items: Option(Int),
    after_items: Option(Int),
  )
}

/// The crude tokens the request's pictures and clips take on its route, by
/// kind, as sizing prices them.
pub type Media {
  Media(images: Int, audio: Int, video: Int)
}

pub type Snapshot {
  Pending(reason: String)
  Ready(
    id: String,
    captured_at: Option(Int),
    provider: Option(String),
    model: String,
    protocol: Option(String),
    context_window_tokens: Option(Int),
    compaction: Compaction,
    sections: List(Section),
    media: Media,
    retained_tool_calls: List(String),
    retained_clips: List(String),
  )
}

fn section(
  id: String,
  label: String,
  kind: SectionKind,
  source: String,
  item_count: Int,
  byte_count: Int,
  content: String,
  omitted: Option(String),
) -> Section {
  lazy_section(
    id,
    label,
    kind,
    source,
    item_count,
    byte_count,
    fn() { content },
    omitted,
  )
}

fn lazy_section(
  id: String,
  label: String,
  kind: SectionKind,
  source: String,
  item_count: Int,
  byte_count: Int,
  content: fn() -> String,
  omitted: Option(String),
) -> Section {
  Section(
    id,
    label,
    kind,
    source,
    int.max(0, item_count),
    int.max(0, byte_count),
    fn() { page_count(content()) },
    fn(limit) { string_prefix(content(), limit) },
    content,
    omitted,
  )
}

fn compaction(
  strategy: Option(String),
  status: CompactionStatus,
  source: Option(String),
  trigger_tokens: Option(Int),
  input_limit_tokens: Option(Int),
  total: Option(size.Total),
  before_items: Option(Int),
  after_items: Option(Int),
) -> Compaction {
  Compaction(
    strategy,
    status,
    source,
    non_negative(trigger_tokens),
    non_negative(input_limit_tokens),
    total,
    None,
    None,
    non_negative(before_items),
    non_negative(after_items),
  )
}

/// Attach the completion's measured input usage to the request that produced it.
/// A newer prepared request starts without a measurement; missing provider usage
/// clears this request's measurement rather than reusing an older completion.
/// The reported input measures this very request, so it replaces a size the
/// strategy had to estimate; a count the provider gave before is kept.
pub fn with_usage(snapshot: Snapshot, metadata: usage.Metadata) -> Snapshot {
  case snapshot {
    Ready(model: model, compaction: compaction, ..) if model == metadata.model -> {
      let #(input, cached) = case metadata.tokens {
        Some(usage.Tokens(
          prompt_tokens: prompt,
          cached_prompt_tokens: cached,
          ..,
        )) -> #(non_negative(Some(prompt)), non_negative(cached))
        None -> #(None, None)
      }
      Ready(
        ..snapshot,
        compaction: Compaction(
          ..compaction,
          total: case compaction.total, input {
            Some(size.Total(counted: True, ..)) as counted, _ -> counted
            _, Some(tokens) ->
              Some(size.total([size.Measured(tokens, size.ReportedUsage)]))
            total, None -> total
          },
          provider_input_tokens: input,
          provider_cached_input_tokens: cached,
        ),
      )
    }
    _ -> snapshot
  }
}

/// The strategy's size for the prepared request, when it recorded one.
pub fn request_size(snapshot: Snapshot) -> Option(size.Total) {
  case snapshot {
    Pending(_) -> None
    Ready(compaction: compaction, ..) -> compaction.total
  }
}

pub fn pending(reason: String) -> Snapshot {
  Pending(reason)
}

fn ready(
  captured_at: Option(Int),
  provider: Option(String),
  model: String,
  protocol: Option(String),
  context_window_tokens: Option(Int),
  compaction: Compaction,
  sections: List(Section),
) -> Snapshot {
  Ready(
    new_identity(),
    non_negative(captured_at),
    provider,
    model,
    protocol,
    non_negative(context_window_tokens),
    compaction,
    sections,
    Media(0, 0, 0),
    [],
    [],
  )
}

/// Build a safe inspector view from the exact request value about to be sent.
/// The input order and byte counts remain exact. Image bodies and opaque
/// provider replay objects are represented without copying their payloads.
/// Identity belongs to the immutable prepared request, not to its UI pages.
pub fn identity(snapshot: Snapshot) -> Option(String) {
  case snapshot {
    Pending(_) -> None
    Ready(id: id, ..) -> Some(id)
  }
}

fn new_identity() -> String {
  crypto.strong_random_bytes(16) |> bit_array.base64_url_encode(False)
}

pub fn from_request(
  captured_at: Option(Int),
  provider: String,
  protocol_name: String,
  protocol: types.Protocol,
  route: size.Route,
  request: types.Request,
  observation: Option(context_size.Observation),
) -> Snapshot {
  let calls =
    list.filter_map(request.input, fn(input) {
      case input {
        types.ToolOutput(id, _, _) -> Ok(id)
        _ -> Error(Nil)
      }
    })
  let images =
    list.flat_map(request.input, fn(input) {
      case input {
        types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
        _ -> []
      }
    })
  let clips =
    images
    |> list.filter(fn(image) { types.media_kind(image) != types.Picture })
    |> list.map(types.image_identity)
  let sections =
    [
      instructions_section(request.instructions),
      history_section(request.input, observation),
      tools_section(protocol, request.tools),
    ]
    |> list.filter_map(option.to_result(_, Nil))
  case
    ready(
      captured_at,
      Some(provider),
      request.model,
      Some(protocol_name),
      observation_capacity(observation),
      observation_compaction(observation),
      sections,
    )
  {
    Ready(..) as snapshot ->
      Ready(
        ..snapshot,
        media: media(route, images),
        retained_tool_calls: calls,
        retained_clips: clips,
      )
    pending -> pending
  }
}

fn media(route: size.Route, images: List(types.Image)) -> Media {
  list.fold(images, Media(0, 0, 0), fn(media, image) {
    let tokens = size.image_tokens(route, image)
    case types.media_kind(image) {
      types.Picture -> Media(..media, images: media.images + tokens)
      types.Audio -> Media(..media, audio: media.audio + tokens)
      types.Video -> Media(..media, video: media.video + tokens)
    }
  })
}

fn tools_section(
  protocol: types.Protocol,
  tools: List(types.Tool),
) -> Option(Section) {
  case tools {
    [] -> None
    tools -> {
      let content =
        provider_request.encode_tools(protocol, tools) |> json.to_string
      Some(section(
        "tools",
        "tool schemas",
        Tools,
        "enabled extension tool registry; exact provider encoding",
        list.length(tools),
        string.code_unit_size(content),
        content,
        None,
      ))
    }
  }
}

fn history_section(
  history: List(types.Input),
  observation: Option(context_size.Observation),
) -> Option(Section) {
  case history {
    [] -> None
    history -> {
      let item_count = list.length(history)
      // Replay items carry their JSON, so the exact byte count serializes
      // nothing; the inspection entries drop retained payloads.
      let byte_count = context_size.inputs_bytes(history)
      let omitted = input_omission(history)
      let entries = list.map(history, inspection_entry)
      let pages = entries_page_count(entries)
      Some(Section(
        "history",
        "prepared conversation",
        History,
        history_source(observation),
        int.max(0, item_count),
        int.max(0, byte_count),
        fn() { pages },
        fn(limit) { entries_prefix(entries, limit) },
        fn() { render_entries(entries) },
        omitted,
      ))
    }
  }
}

fn instructions_section(instructions: Option(String)) -> Option(Section) {
  case instructions {
    None -> None
    Some(instructions) ->
      Some(section(
        "instructions",
        "system instructions",
        Instructions,
        "albedo core + enabled extension instructions",
        1,
        string.code_unit_size(instructions),
        instructions,
        None,
      ))
  }
}

pub fn retained_clips(
  snapshot: Snapshot,
  model: String,
) -> Option(#(Int, List(String))) {
  case snapshot {
    Ready(captured_at: Some(at), model: prepared, retained_clips: clips, ..)
      if prepared == model
    -> Some(#(at, clips))
    _ -> None
  }
}

/// Tool calls in the exact prepared request, not in the durable history.
pub fn retained_tool_calls(snapshot: Snapshot) -> Option(List(String)) {
  case snapshot {
    Pending(_) -> None
    Ready(retained_tool_calls: calls, ..) -> Some(calls)
  }
}

fn inspection_entry(input: types.Input) -> InspectionEntry {
  case input {
    types.User(text) -> UserText(text, 7 + scalar_count(text))
    types.UserImage(text, images) -> {
      let meta = list.map(images, image_metadata)
      UserImageText(text, meta, 7 + scalar_count(text) + images_scalars(meta))
    }
    types.Assistant(text) -> AssistantText(text, 12 + scalar_count(text))
    types.ToolOutput(id, output, images) -> {
      let meta = list.map(images, image_metadata)
      ToolResult(
        id,
        output,
        meta,
        16 + scalar_count(id) + scalar_count(output) + images_scalars(meta),
      )
    }
    types.Replay(_) -> ReplayMarker
  }
}

fn image_metadata(image: types.Image) -> ImageMetadata {
  let #(mime, width, height, bytes) = types.image_meta(image)
  ImageMetadata(mime, width, height, bytes)
}

fn render_entries(entries: List(InspectionEntry)) -> String {
  entries
  |> list.map(render_entry)
  |> string.join(
    "

",
  )
}

fn render_entry(entry: InspectionEntry) -> String {
  case entry {
    UserText(text, _) -> "[user]
" <> text
    UserImageText(text, images, _) -> "[user]
" <> text <> string.concat(
        list.map(images, fn(image) { "\n" <> image_label(image) }),
      )
    AssistantText(text, _) -> "[assistant]
" <> text
    ToolResult(id, output, images, _) -> "[tool output · " <> id <> "]
" <> output <> string.concat(
        list.map(images, fn(image) { "\n" <> image_label(image) }),
      )
    ReplayMarker -> "[provider replay item · opaque provider payload omitted]"
  }
}

fn image_label(image: ImageMetadata) -> String {
  let ImageMetadata(mime, width, height, bytes) = image
  "[image · "
  <> mime
  <> " · "
  <> int.to_string(width)
  <> "×"
  <> int.to_string(height)
  <> " · "
  <> int.to_string(bytes)
  <> " decoded bytes · payload omitted]"
}

fn input_omission(inputs: List(types.Input)) -> Option(String) {
  let reasons =
    inputs
    |> list.flat_map(fn(input) {
      case input {
        types.UserImage(_, _) | types.ToolOutput(_, _, [_, ..]) -> [
          "image base64 payload",
        ]
        types.Replay(_) -> ["opaque provider replay payload"]
        _ -> []
      }
    })
  case reasons {
    [] -> None
    reasons -> Some(reasons |> list.unique |> string.join("; "))
  }
}

fn observation_capacity(
  observation: Option(context_size.Observation),
) -> Option(Int) {
  option.then(observation, fn(obs) { obs.input_limit_tokens })
}

fn observation_compaction(
  observation: Option(context_size.Observation),
) -> Compaction {
  case observation {
    None -> compaction(None, NotConfigured, None, None, None, None, None, None)
    Some(obs) ->
      compaction(
        Some(obs.strategy),
        case obs.status {
          "not_needed" -> NotNeeded
          "compacted" -> Compacted
          _ -> Unknown
        },
        Some(obs.source),
        obs.trigger_tokens,
        obs.input_limit_tokens,
        obs.size,
        obs.before_items,
        obs.after_items,
      )
  }
}

fn history_source(observation: Option(context_size.Observation)) -> String {
  case observation {
    Some(value) -> value.history_source
    None -> "durable transcript without a selected compaction strategy"
  }
}

/// Metadata and bounded previews only. Full inspectable text is returned by
/// `page`, one bounded page at a time.
pub fn summary(snapshot: Snapshot) -> json.Json {
  case snapshot {
    Pending(reason) ->
      json.object([
        #("state", json.string("pending")),
        #("reason", json.string(reason)),
      ])
    Ready(
      id,
      captured_at,
      provider,
      model,
      protocol,
      context_window_tokens,
      compacted,
      sections,
      media,
      _,
      _,
    ) ->
      // Optional detail fields lead the wire order; absent ones are omitted.
      json.object(
        list.flatten([
          events.opt("context_window_tokens", context_window_tokens, json.int),
          events.opt("protocol", protocol, json.string),
          events.opt("provider", provider, json.string),
          events.opt("captured_at", captured_at, json.int),
          [
            #("state", json.string("ready")),
            #("snapshot_id", json.string(id)),
            #("model", json.string(model)),
            #("compaction", compaction_json(compacted)),
            #("sections", json.array(sections, section_json)),
            #(
              "media_tokens",
              wire_sessions.encode_context_media_tokens(media_tokens(media)),
            ),
          ],
        ]),
      )
  }
}

pub fn media_tokens(media: Media) -> wire_sessions.ContextMediaTokens {
  wire_sessions.ContextMediaTokens(
    images: media.images,
    audio: media.audio,
    video: media.video,
  )
}

pub type SectionPage {
  SectionPage(
    snapshot_id: String,
    section_id: String,
    page: Int,
    page_count: Int,
    text: String,
    omitted: Option(String),
  )
}

/// A page is capped at 8,000 Unicode scalars, at most 32,000 UTF-8 bytes.
/// Combining marks cannot enlarge a page beyond the byte limit.
pub fn page(
  snapshot: Snapshot,
  section_id: String,
  index: Int,
) -> Result(SectionPage, String) {
  case snapshot {
    Pending(_) -> Error("no request has been prepared")
    Ready(id: id, sections: sections, ..) -> {
      use section <- result.try(
        list.find(sections, fn(section) { section.id == section_id })
        |> result.replace_error("context section not found"),
      )
      let pages = section.page_count()
      case index >= 0 && index < pages {
        False -> Error("context page not found")
        True ->
          Ok(SectionPage(
            id,
            section.id,
            index,
            pages,
            scalar_page(section.content(), index, page_characters),
            section.omitted,
          ))
      }
    }
  }
}

fn section_json(section: Section) -> json.Json {
  json.object([
    #("id", json.string(section.id)),
    #("label", json.string(section.label)),
    #("kind", json.string(kind_name(section.kind))),
    #("source", json.string(section.source)),
    #("item_count", json.int(section.item_count)),
    #("byte_count", json.int(section.byte_count)),
    #("preview", json.string(section_preview(section))),
    #("pages", json.int(section.page_count())),
  ])
}

/// A completion can replace the prepared estimate with reported usage.
pub fn compaction_source(value: Compaction) -> Option(String) {
  option.map(value.source, context_size.describe_source(_, value.total))
}

fn compaction_json(value: Compaction) -> json.Json {
  json.object(
    list.flatten([
      events.opt("after_items", value.after_items, json.int),
      events.opt("before_items", value.before_items, json.int),
      events.opt(
        "provider_cached_input_tokens",
        value.provider_cached_input_tokens,
        json.int,
      ),
      events.opt("provider_input_tokens", value.provider_input_tokens, json.int),
      events.opt("size", value.total, fn(total) {
        wire_sessions.encode_size(usage.wire_size(total))
      }),
      events.opt("input_limit_tokens", value.input_limit_tokens, json.int),
      events.opt("trigger_tokens", value.trigger_tokens, json.int),
      events.opt("source", compaction_source(value), json.string),
      events.opt("strategy", value.strategy, json.string),
      [#("status", json.string(status_name(value.status)))],
    ]),
  )
}

fn section_preview(section: Section) -> String {
  // Take enough leading text to cover leading whitespace and `preview_characters`
  // scalars without rendering or copying the rest of the section.
  let #(head, more) = section.preview_prefix(preview_characters * 2 + 64)
  let clean =
    head
    |> string.replace(
      "
",
      " ",
    )
    |> string.trim
  let prefix = scalar_page(clean, 0, preview_characters)
  case more || string.code_unit_size(prefix) < string.code_unit_size(clean) {
    True -> scalar_page(clean, 0, preview_characters - 1) <> "…"
    False -> prefix
  }
}

fn string_prefix(content: String, limit: Int) -> #(String, Bool) {
  let prefix = scalar_page(content, 0, limit)
  #(prefix, string.code_unit_size(prefix) < string.code_unit_size(content))
}

fn entries_page_count(entries: List(InspectionEntry)) -> Int {
  let scalars =
    list.index_fold(entries, 0, fn(total, entry, index) {
      let sep = case index > 0 {
        True -> 2
        False -> 0
      }
      total + sep + entry_scalars(entry)
    })
  { scalars + page_characters - 1 } / page_characters
}

fn entry_scalars(entry: InspectionEntry) -> Int {
  case entry {
    UserText(_, scalars)
    | UserImageText(_, _, scalars)
    | AssistantText(_, scalars)
    | ToolResult(_, _, _, scalars) -> scalars
    ReplayMarker -> 57
  }
}

fn images_scalars(images: List(ImageMetadata)) -> Int {
  list.fold(images, 0, fn(total, image) {
    total + 1 + scalar_count(image_label(image))
  })
}

fn entries_prefix(
  entries: List(InspectionEntry),
  limit: Int,
) -> #(String, Bool) {
  entries_prefix_loop(entries, limit, "", 0)
}

fn entries_prefix_loop(
  entries: List(InspectionEntry),
  limit: Int,
  acc: String,
  acc_scalars: Int,
) -> #(String, Bool) {
  case entries {
    [] -> #(acc, False)
    [entry, ..rest] -> {
      let piece = case acc {
        "" -> render_entry(entry)
        _ -> "

" <> render_entry(entry)
      }
      let next = acc <> piece
      let next_scalars = acc_scalars + scalar_count(piece)
      case next_scalars >= limit {
        True -> {
          let cut = scalar_page(next, 0, limit)
          #(
            cut,
            rest != []
              || string.code_unit_size(cut) < string.code_unit_size(next),
          )
        }
        False -> entries_prefix_loop(rest, limit, next, next_scalars)
      }
    }
  }
}

fn page_count(content: String) -> Int {
  scalar_page_count(content, page_characters)
}

fn scalar_count(content: String) -> Int {
  scalars.length(content)
}

fn scalar_page_count(content: String, scalars_per_page: Int) -> Int {
  { scalar_count(content) + scalars_per_page - 1 } / scalars_per_page
}

/// Page `index` of `content`, copied so a small page does not keep the whole
/// rendered history alive.
fn scalar_page(content: String, index: Int, scalars_per_page: Int) -> String {
  scalars.slice(content, index * scalars_per_page, scalars_per_page)
}

fn kind_name(kind: SectionKind) -> String {
  case kind {
    Instructions -> "instructions"
    History -> "history"
    Tools -> "tools"
    Other -> "other"
  }
}

fn status_name(status: CompactionStatus) -> String {
  case status {
    NotConfigured -> "not_configured"
    NotNeeded -> "not_needed"
    Compacted -> "compacted"
    Unknown -> "unknown"
  }
}

fn non_negative(value: Option(Int)) -> Option(Int) {
  case value {
    Some(value) if value >= 0 -> Some(value)
    _ -> None
  }
}
