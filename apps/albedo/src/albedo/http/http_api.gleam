//// Protocol 3 HTTP admission and wire values. Domain owners decide effects;
//// this module validates client syntax for session creation, input, ACP
//// attachment, and paging. The shared failure, reply, and request decoding
//// contract lives in `albedo_sdk/http_api`.

import albedo/assembly/acp/acp
import albedo/platform/refusal
import albedo/records/attachments/uploads
import albedo/records/storage/operations
import albedo/session/session/creation
import albedo_bytes
import albedo_bytes/scalars
import albedo_clock
import albedo_http
import albedo_json
import albedo_model
import albedo_sdk/compaction_prompt
import albedo_sdk/editor_mcp
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/prompts
import albedo_wire
import albedo_wire/common
import albedo_wire/sessions as wire
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

pub const ordinary_body_limit = 65_536

/// Room for a full 1 MiB encoded prompt value plus the enclosing session
/// request fields.
pub const session_body_limit = 1_114_112

/// Room for message text, ten 5 MiB images and 20 MiB of files, base64 encoded.
pub const input_body_limit = 100_200_000

/// The most images one message may attach.
const max_message_images = 10

/// The most pasted texts one message may carry.
const max_message_pastes = 20

pub type ImageUpload {
  ImageUpload(mime_type: String, data: String)
  UploadReference(id: String)
}

pub type Input {
  MessageInput(
    text: String,
    images: List(ImageUpload),
    pastes: List(String),
    files: List(uploads.Upload),
    client_id: Option(String),
    observed_answer: Option(String),
  )
  ContinueInput(client_id: Option(String))
  SkillInput(
    candidate_id: String,
    catalog_revision: String,
    arguments: String,
    client_id: Option(String),
  )
  CommandInput(
    command_id: String,
    arguments: Dynamic,
    client_id: Option(String),
  )
  AcpPromptInput(blocks: List(acp.Block))
}

pub type AcpAttach {
  AcpAttach(workspace: String, servers: List(editor_mcp.McpServer))
}

/// What an interrupt stops: the run and inputs a caller observed, or
/// whatever runs and waits when the session handles the request.
pub type Interrupt {
  Observed(run_id: Option(String), through_input_order: Int)
  Current
}

/// 16 random bytes as lowercase hex. The listener captures this identity
/// once at daemon startup.
pub fn instance_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode
  |> string.lowercase
}

pub fn catalog_unavailable(detail: String) -> sdk_http_api.Failure {
  sdk_http_api.Failure(503, "catalog_item_unavailable", detail)
}

/// Catalog entries have an individual limit as well as the page budget.
pub fn bounded_catalog(
  values: List(item),
  budget: Int,
  encode: fn(item) -> json.Json,
) -> Result(List(item), sdk_http_api.Failure) {
  sdk_http_api.bounded_prefix(
    values,
    budget,
    fn(item) {
      let value = encode(item)
      let bytes = sdk_http_api.encoded_size(value)
      case bytes > 65_536 {
        True ->
          Error(catalog_unavailable(
            "catalog item exceeds its encoded size limit",
          ))
        False -> Ok(#(value, bytes + 1))
      }
    },
    [],
  )
  |> result.map(fn(items) { list.map(items, fn(item) { item.0 }) })
}

/// A request body, and whether the client had already sent bytes past it.
/// Those bytes are pipelined requests, which mist cannot keep for its next
/// read, so the daemon answers this request and closes the connection.
pub type Body {
  Body(bytes: BitArray, pipelined: Bool)
}

/// A body of exactly `length` bytes, which the caller has checked against its
/// limit. Mist reads a body it has buffered whole as everything after the
/// head, so a buffer longer than the body is split here.
pub fn read_fixed(
  req: request.Request(mist.Connection),
  length: Int,
) -> Result(Body, mist.ReadError) {
  case body_source(req.body) {
    Ok(#(<<body:bytes-size(length), rest:bytes>>, _)) if rest != <<>> ->
      Ok(Body(body, True))
    _ ->
      mist.read_body(req, length)
      |> result.map(fn(read) { Body(read.body, False) })
  }
}

/// A chunked request body of at most `limit` bytes. Mist 6's whole-body
/// chunked reader does not enforce its byte limit, so this decodes the framing
/// itself and refuses an oversized chunk before reading its payload. The whole
/// body must arrive within 15 seconds.
pub fn read_chunked(
  connection: mist.Connection,
  limit: Int,
) -> Result(Body, mist.ReadError) {
  case body_source(connection) {
    Error(Nil) -> Error(mist.MalformedBody)
    Ok(#(buffered, receive)) ->
      case decode_chunked(buffered, receive, limit) {
        Ok(#(body, rest)) -> Ok(Body(body, rest != <<>>))
        Error(Malformed) -> Error(mist.MalformedBody)
        Error(TooLarge) -> Error(mist.ExcessBody)
      }
  }
}

/// Reads and discards the rest of a body the daemon refused: `remaining`
/// bytes of a body of known length, or, for a chunked one, until the client
/// pauses for a second. At most `cap` bytes are read, within 30 seconds;
/// past either the connection closes with the rest unread.
pub fn discard(
  connection: mist.Connection,
  remaining: Option(Int),
  cap: Int,
) -> Nil {
  case body_source(connection) {
    Error(Nil) -> Nil
    Ok(#(buffered, receive)) -> {
      let goal = case remaining {
        Some(length) -> int.min(length - bit_array.byte_size(buffered), cap)
        None -> cap
      }
      discarding(receive, goal, albedo_clock.monotonic_ms() + 30_000)
    }
  }
}

fn discarding(
  receive: fn(Int, Int) -> Result(BitArray, Dynamic),
  goal: Int,
  deadline: Int,
) -> Nil {
  let wait = int.min(1000, deadline - albedo_clock.monotonic_ms())
  use <- bool.guard(goal <= 0 || wait <= 0, Nil)
  case receive(0, wait) {
    Ok(bytes) ->
      discarding(receive, goal - bit_array.byte_size(bytes), deadline)
    Error(_) -> Nil
  }
}

/// Decode a chunked body of at most `limit` bytes from the bytes already
/// `buffered` and then `receive(amount, timeout_ms)`, within 15 seconds.
/// Answers the body and the bytes that followed its trailers. `read_chunked`
/// is the only production caller; tests feed it wire bytes directly.
pub fn decode_chunked(
  buffered: BitArray,
  receive: fn(Int, Int) -> Result(BitArray, Dynamic),
  limit: Int,
) -> Result(#(BitArray, BitArray), ChunkError) {
  let source = Source(receive, albedo_clock.monotonic_ms() + 15_000)
  chunks(source, buffered, limit, [])
}

pub type ChunkError {
  TooLarge
  Malformed
}

/// Reads more of the request from its socket until the body's deadline.
type Source {
  Source(receive: fn(Int, Int) -> Result(BitArray, Dynamic), deadline: Int)
}

/// The body's chunks, then whatever followed its trailers.
fn chunks(
  source: Source,
  buffered: BitArray,
  remaining: Int,
  pieces: List(BitArray),
) -> Result(#(BitArray, BitArray), ChunkError) {
  use #(line, rest) <- result.try(line(source, buffered, 8192))
  let digits = case albedo_bytes.split_once(line, <<";">>) {
    Ok(#(digits, _)) -> digits
    Error(Nil) -> line
  }
  use size <- result.try(chunk_size(digits))
  case size {
    0 -> {
      use trailing <- result.map(trailers(source, rest, 8192))
      #(bit_array.concat(list.reverse(pieces)), trailing)
    }
    _ if size > remaining -> Error(TooLarge)
    _ -> {
      use #(payload, rest) <- result.try(exact(source, rest, size))
      use #(ending, rest) <- result.try(exact(source, rest, 2))
      case ending {
        <<13, 10>> ->
          chunks(source, rest, remaining - size, [payload, ..pieces])
        _ -> Error(Malformed)
      }
    }
  }
}

/// One to sixteen hex digits.
fn chunk_size(digits: BitArray) -> Result(Int, ChunkError) {
  let size = bit_array.byte_size(digits)
  use text <- result.try(
    bit_array.to_string(digits) |> result.replace_error(Malformed),
  )
  case size > 0 && size <= 16 && all_bytes(digits, is_hex_digit) {
    True -> int.base_parse(text, 16) |> result.replace_error(Malformed)
    False -> Error(Malformed)
  }
}

/// Trailer fields up to the blank line that ends them. A trailer may not set a
/// field that frames or authorizes the request.
fn trailers(
  source: Source,
  buffered: BitArray,
  remaining: Int,
) -> Result(BitArray, ChunkError) {
  use #(line, rest) <- result.try(line(source, buffered, remaining))
  case line {
    <<>> -> Ok(rest)
    _ -> {
      use #(name, _) <- result.try(
        albedo_bytes.split_once(line, <<":">>)
        |> result.replace_error(Malformed),
      )
      use name <- result.try(
        bit_array.to_string(name) |> result.replace_error(Malformed),
      )
      let forbidden = [
        "authorization", "content-length", "transfer-encoding", "content-type",
        "origin", "host",
      ]
      case is_token(name) && !list.contains(forbidden, string.lowercase(name)) {
        True ->
          trailers(source, rest, remaining - bit_array.byte_size(line) - 2)
        False -> Error(Malformed)
      }
    }
  }
}

/// A field name's token characters. Like the regular expression this
/// replaced, a single final newline is allowed.
fn is_token(name: String) -> Bool {
  let name = case string.ends_with(name, "\n") {
    True -> scalars.take(name, scalars.length(name) - 1)
    False -> name
  }
  albedo_http.is_field_name(name)
}

fn is_hex_digit(byte: Int) -> Bool {
  { byte >= 0x30 && byte <= 0x39 }
  || { byte >= 0x41 && byte <= 0x46 }
  || { byte >= 0x61 && byte <= 0x66 }
}

fn all_bytes(bytes: BitArray, accept: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> accept(byte) && all_bytes(rest, accept)
    _ -> True
  }
}

/// A line ending in CRLF that starts within `limit` bytes.
fn line(
  source: Source,
  buffered: BitArray,
  limit: Int,
) -> Result(#(BitArray, BitArray), ChunkError) {
  use <- bool.guard(limit <= 0, Error(Malformed))
  case albedo_bytes.split_once(buffered, <<13, 10>>) {
    Ok(#(line, rest)) ->
      case bit_array.byte_size(line) <= limit {
        True -> Ok(#(line, rest))
        False -> Error(Malformed)
      }
    Error(Nil) ->
      case bit_array.byte_size(buffered) < limit {
        True -> {
          use more <- result.try(receive(source, 1))
          line(source, bit_array.append(buffered, more), limit)
        }
        False -> Error(Malformed)
      }
  }
}

/// Exactly `size` bytes.
fn exact(
  source: Source,
  buffered: BitArray,
  size: Int,
) -> Result(#(BitArray, BitArray), ChunkError) {
  case buffered {
    <<value:bytes-size(size), rest:bytes>> -> Ok(#(value, rest))
    _ -> {
      use more <- result.try(receive(
        source,
        size - bit_array.byte_size(buffered),
      ))
      exact(source, bit_array.append(buffered, more), size)
    }
  }
}

fn receive(source: Source, amount: Int) -> Result(BitArray, ChunkError) {
  let timeout = source.deadline - albedo_clock.monotonic_ms()
  use <- bool.guard(timeout <= 0, Error(Malformed))
  case source.receive(amount, timeout) {
    Ok(bytes) if bytes != <<>> -> Ok(bytes)
    _ -> Error(Malformed)
  }
}

/// The bytes mist buffered past the request head and a reader for more, for
/// a request whose body mist has not started reading.
@external(erlang, "albedo_http_api", "body_source")
fn body_source(
  connection: mist.Connection,
) -> Result(#(BitArray, fn(Int, Int) -> Result(BitArray, Dynamic)), Nil)

/// OpenAPI minLength counts spaces. Identifiers and paths used to select
/// a daemon resource also need at least one visible character.
pub fn require_nonblank(
  values: List(String),
) -> Result(Nil, sdk_http_api.Failure) {
  use <- bool.guard(
    when: list.any(values, fn(value) { string.trim(value) == "" }),
    return: Error(sdk_http_api.invalid("request fields have invalid values")),
  )
  Ok(Nil)
}

pub fn creation(
  req: request.Request(BitArray),
) -> Result(creation.Intent, sdk_http_api.Failure) {
  use body <- result.try(sdk_http_api.schema_body(
    req,
    with_prompt_shorthand(wire.session_creation_request_decoder()),
  ))
  case body {
    wire.SessionCreationRequestNew(value) -> {
      let profile = option.flatten(value.provider_profile)
      let model = option.flatten(value.model)
      use _ <- result.try(
        require_nonblank(option.values([Some(value.workspace), profile, model])),
      )
      use prompt_values <- result.try(prompt_set(option.flatten(value.prompts)))
      Ok(creation.NewSession(
        workspace: value.workspace,
        name: option.flatten(value.name),
        provider_profile: profile,
        model:,
        effort: option.flatten(value.effort),
        context_window: option.flatten(value.context_window),
        cyber_access: option.map(
          option.flatten(value.cyber_access),
          wire.new_session_request_cyber_access_to_string,
        ),
        prompts: prompt_values,
        assistant_name: option.flatten(value.assistant_name),
      ))
    }
    wire.SessionCreationRequestFork(value) -> {
      use _ <- result.try(
        require_nonblank([value.source_session_id, value.checkpoint_id]),
      )
      Ok(creation.ForkSession(
        value.source_session_id,
        value.checkpoint_id,
        option.flatten(value.name),
      ))
    }
    wire.SessionCreationRequestSideQuestion(value) -> {
      use _ <- result.try(require_nonblank([value.source_session_id]))
      Ok(creation.SideQuestionSession(
        value.source_session_id,
        value.side_question_id,
        option.flatten(value.name),
        None,
      ))
    }
    wire.SessionCreationRequestChild(value) -> {
      use _ <- result.try(require_nonblank([value.name, value.task]))
      child_intent(value)
    }
    wire.SessionCreationRequestAcp(value) -> {
      use attach <- result.try(attachment(value.workspace, value.mcp_servers))
      Ok(creation.AcpSession(attach.workspace, attach.servers, []))
    }
  }
}

fn child_intent(
  value: wire.ChildSessionRequest,
) -> Result(creation.Intent, sdk_http_api.Failure) {
  let model = option.flatten(value.model)
  use _ <- result.try(
    require_nonblank([value.parent_id, value.address, ..option.values([model])]),
  )
  use prompt_values <- result.try(prompt_set(option.flatten(value.prompts)))
  Ok(creation.ChildSession(
    parent_id: value.parent_id,
    address: value.address,
    name: value.name,
    initial_input_id: value.initial_input_id,
    task: value.task,
    model:,
    effort: option.flatten(value.effort),
    prompts: prompt_values,
    assistant_name: option.flatten(value.assistant_name),
  ))
}

/// Reconstruct exactly what the old transport accepted, including requests
/// that never produced a child. The registry recorded refusals for malformed
/// input IDs after fingerprinting the request. Only a saved decision or a
/// creation record can authorize this fallback.
pub fn retained_child(
  req: request.Request(BitArray),
) -> Result(creation.Intent, sdk_http_api.Failure) {
  sdk_http_api.schema_body(
    req,
    albedo_wire.closed(
      [
        "kind", "parent_id", "address", "name", "initial_input_id", "task",
        "model", "effort", "prompts", "assistant_name",
      ],
      {
        use _ <- decode.field("kind", albedo_wire.constant_string("child"))
        let id = bounded_string(512, True)
        use parent <- decode.field("parent_id", id)
        use address <- decode.field("address", id)
        use name <- decode.field("name", bounded_string(4096, False))
        use input_id <- decode.field("initial_input_id", id)
        use task <- decode.field("task", decode.string)
        use model <- decode.optional_field("model", None, decode.optional(id))
        use effort <- optional_text("effort", 100)
        use prompt_values <- decode.optional_field(
          "prompts",
          None,
          decode.optional(prompts.decoder()),
        )
        use assistant_name <- optional_text("assistant_name", 128)
        decode.success(creation.ChildSession(
          parent,
          address,
          name,
          input_id,
          task,
          model,
          effort,
          prompt_values,
          assistant_name,
        ))
      },
    ),
  )
}

// Earlier clients sent system instructions directly as a string. Expand
// only that spelling, then validate the entire request with the same schema.
pub fn with_prompt_shorthand(decoder: decode.Decoder(a)) -> decode.Decoder(a) {
  let shorthand = {
    use text <- decode.field("prompts", decode.string)
    use fields <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
    let prompts =
      dynamic.properties([#(dynamic.string("system"), dynamic.string(text))])
    let value =
      dict.insert(fields, dynamic.string("prompts"), prompts)
      |> dict.to_list
      |> dynamic.properties
    case decode.run(value, decoder) {
      Ok(request) -> decode.success(request)
      Error(_) -> decoder
    }
  }
  decode.one_of(decoder, [shorthand])
}

pub fn prompt_set(
  value: Option(common.PromptSet),
) -> Result(Option(prompts.PromptSet), sdk_http_api.Failure) {
  case value {
    None -> Ok(None)
    Some(set) -> {
      let policy =
        option.map(option.flatten(set.compaction), compaction_prompt.from_wire)
      let sources =
        list.map(option.unwrap(set.sources, []), fn(source) {
          prompts.Source(
            source.name,
            source.path,
            option.flatten(source.workspace),
            option.flatten(source.id),
            option.flatten(source.revision),
          )
        })
      prompts.PromptSet(option.flatten(set.system), policy, sources)
      |> prompts.validate
      |> result.map(Some)
      |> result.map_error(sdk_http_api.invalid)
    }
  }
}

pub fn acp_attach(
  req: request.Request(BitArray),
) -> Result(AcpAttach, sdk_http_api.Failure) {
  use body <- result.try(sdk_http_api.schema_body(
    req,
    wire.acp_attach_request_decoder(),
  ))
  attachment(body.workspace, body.mcp_servers)
}

fn attachment(
  workspace: String,
  servers: List(wire.ACPMCPServer),
) -> Result(AcpAttach, sdk_http_api.Failure) {
  use _ <- result.try(require_nonblank([workspace]))
  use servers <- result.try(list.try_map(servers, mcp_server))
  Ok(AcpAttach(workspace, servers))
}

fn mcp_server(
  server: wire.ACPMCPServer,
) -> Result(editor_mcp.McpServer, sdk_http_api.Failure) {
  case
    server.type_,
    server.command,
    server.args,
    server.env,
    server.url,
    server.headers
  {
    None, Some(command), Some(args), Some(env), None, None -> {
      use _ <- result.try(require_nonblank([command]))
      let variables =
        list.map(env, fn(item) { editor_mcp.EnvVariable(item.name, item.value) })
      Ok(editor_mcp.McpServer(server.name, command, args, variables))
    }
    Some(wire.ACPMCPServerTypeHttp), None, None, None, Some(url), Some(headers)
    -> {
      use _ <- result.try(
        require_nonblank([url, ..list.map(headers, fn(header) { header.name })]),
      )
      let headers =
        list.map(headers, fn(item) { editor_mcp.Header(item.name, item.value) })
      Ok(editor_mcp.HttpServer(server.name, url, headers))
    }
    _, _, _, _, _, _ -> Error(sdk_http_api.invalid("invalid editor MCP server"))
  }
}

/// The ACP attachment token header, as the digest the daemon keeps.
pub fn attachment_token(
  req: request.Request(a),
) -> Result(Option(acp.Digest), sdk_http_api.Failure) {
  optional_attachment_digest(
    request.get_header(req, "albedo-attachment-token") |> option.from_result,
  )
}

/// Convert an already decoded optional attachment token header into its digest.
pub fn optional_attachment_digest(
  token: Option(String),
) -> Result(Option(acp.Digest), sdk_http_api.Failure) {
  case token {
    None -> Ok(None)
    Some(value) -> attachment_digest(value) |> result.map(Some)
  }
}

pub fn attachment_digest(
  token: String,
) -> Result(acp.Digest, sdk_http_api.Failure) {
  acp.digest(token)
  |> result.replace_error(sdk_http_api.invalid("attachment token is malformed"))
}

pub fn require_attachment_token(
  req: request.Request(a),
) -> Result(acp.Digest, sdk_http_api.Failure) {
  use token <- result.try(attachment_token(req))
  option.to_result(token, sdk_http_api.missing_attachment_token)
}

fn optional_client_id(
  next: fn(Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(
    "client_id",
    None,
    decode.map(albedo_wire.text_max(512), Some),
    next,
  )
}

fn bounded_string(maximum: Int, nonempty: Bool) -> decode.Decoder(String) {
  use value <- decode.then(albedo_wire.text_max(maximum))
  case !nonempty || string.trim(value) != "" {
    True -> decode.success(value)
    False -> decode.failure(value, "non-blank string")
  }
}

fn optional_text(
  key: String,
  maximum: Int,
  next: fn(Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(
    key,
    None,
    decode.optional(bounded_string(maximum, False)),
    next,
  )
}

fn optional_dynamic(
  key: String,
  next: fn(Option(Dynamic)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(key, None, decode.map(decode.dynamic, Some), next)
}

// The JSON reader has already validated the syntax of opaque ACP metadata.
// Keep those values intact without rebuilding arbitrary JSON trees in the
// schema validator. All other fields, including unknown ones, reach it.
fn acp_fields(
  decoder: decode.Decoder(a),
  metadata: List(String),
  next: fn(a) -> decode.Decoder(acp.Block),
) -> decode.Decoder(acp.Block) {
  use fields <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
  let body =
    fields
    |> dict.drop(list.map(metadata, dynamic.string))
    |> dict.to_list
    |> dynamic.properties
  case decode.run(body, decoder) {
    Error(_) -> invalid_block()
    Ok(block) -> next(block)
  }
}

fn invalid_block() -> decode.Decoder(acp.Block) {
  decode.failure(acp.TextBlock("", None, None), "ACP prompt block")
}

fn acp_block() -> decode.Decoder(acp.Block) {
  use kind <- decode.field("type", decode.string)
  use annotations <- optional_dynamic("annotations")
  use meta <- optional_dynamic("meta")
  let metadata = ["annotations", "meta"]
  case kind {
    "text" -> {
      use block <- acp_fields(wire.acp_text_block_decoder(), metadata)
      decode.success(acp.TextBlock(block.text, annotations, meta))
    }
    // Unsupported images must be able to recover their original refusal.
    "image" ->
      albedo_wire.closed(["type", "mime_type", "data", "uri", ..metadata], {
        use mime_type <- decode.field("mime_type", bounded_string(256, True))
        use data <- decode.field(
          "data",
          bounded_string(albedo_model.max_image_encoded_bytes, True),
        )
        use uri <- optional_text("uri", 8192)
        decode.success(acp.ImageBlock(mime_type, data, uri, annotations, meta))
      })
    "resource" ->
      albedo_wire.closed(
        ["type", "resource", ..metadata],
        decode.at(["resource"], {
          use inner_meta <- optional_dynamic("meta")
          use contents <- acp_fields(
            wire.acp_embedded_resource_contents_decoder(),
            ["meta"],
          )
          case acp_resource(contents, inner_meta) {
            Error(_) -> invalid_block()
            Ok(value) ->
              decode.success(acp.EmbeddedResource(value, annotations, meta))
          }
        }),
      )
    "resource_link" -> {
      // Preserve the input reader's integer check. JSON Schema accepts 1.0.
      use size <- decode.optional_field(
        "size",
        None,
        decode.optional(decode.int),
      )
      use link <- acp_fields(wire.acp_resource_link_block_decoder(), metadata)
      case acp.file_path(link.uri) {
        Error(_) -> invalid_block()
        Ok(path) ->
          decode.success(acp.ResourceLink(
            link.uri,
            link.name,
            option.flatten(link.title),
            option.flatten(link.description),
            option.flatten(link.mime_type),
            size,
            path,
            annotations,
            meta,
          ))
      }
    }
    _ -> invalid_block()
  }
}

fn acp_blocks() -> decode.Decoder(List(acp.Block)) {
  use blocks <- decode.then(decode.list(acp_block()))
  let images =
    list.count(blocks, fn(block) {
      case block {
        acp.ImageBlock(..) -> True
        _ -> False
      }
    })
  case
    blocks != [] && list.length(blocks) <= 256,
    images <= max_message_images
  {
    False, _ -> decode.failure(blocks, "one to 256 ACP prompt blocks")
    True, False -> decode.failure(blocks, "at most 10 ACP prompt images")
    True, True -> decode.success(blocks)
  }
}

fn acp_resource(
  resource: wire.ACPEmbeddedResourceContents,
  meta: Option(Dynamic),
) -> Result(acp.Resource, Nil) {
  use <- bool.guard(string.trim(resource.uri) == "", Error(Nil))
  let payload = case resource {
    wire.ACPEmbeddedResourceContentsText(text:, ..) ->
      Ok(acp.ResourceText(text))
    wire.ACPEmbeddedResourceContentsBlob(blob:, ..) -> {
      use bytes <- result.try(bit_array.base64_decode(blob))
      case
        bit_array.base64_encode(bytes, True) == blob
        || bit_array.base64_encode(bytes, False) == blob
      {
        True -> Ok(acp.ResourceBlob(blob))
        False -> Error(Nil)
      }
    }
  }
  result.map(payload, fn(value) {
    acp.Resource(resource.uri, option.flatten(resource.mime_type), value, meta)
  })
}

/// Inspect the transport shape once, before looking up the durable decision.
/// The public InputRequest schema includes admission rules (for example a
/// nonempty message and supported media types). Applying those here would
/// lose a stored refusal and allow the input ID to be reused. Check IDs
/// with bounded readers and leave command arguments opaque so schema
/// validation does not rebuild a large, arbitrary JSON tree.
pub fn input(
  req: request.Request(BitArray),
) -> Result(Input, sdk_http_api.Failure) {
  use raw <- result.try(sdk_http_api.json_body(req))
  use kind <- result.try(
    decode.run(raw, decode.field("kind", decode.string, decode.success))
    |> result.replace_error(sdk_http_api.invalid("missing input kind")),
  )
  case kind {
    "acp_prompt" ->
      decode_wire(
        raw,
        albedo_wire.closed(["kind", "blocks"], {
          use blocks <- decode.field("blocks", acp_blocks())
          decode.success(AcpPromptInput(blocks))
        }),
      )
    "message" -> message_input(raw)
    "continue" ->
      decode_wire(raw, wire.continue_input_request_decoder())
      |> result.map(fn(body) { ContinueInput(body.client_id) })
    "skill" -> {
      use body <- result.try(decode_wire(
        raw,
        wire.skill_input_request_decoder(),
      ))
      use _ <- result.try(
        require_nonblank([body.candidate_id, body.catalog_revision]),
      )
      Ok(SkillInput(
        body.candidate_id,
        body.catalog_revision,
        body.arguments,
        body.client_id,
      ))
    }
    "command" -> command_input(raw)
    _ -> Error(sdk_http_api.invalid("unknown input kind"))
  }
}

fn decode_wire(
  raw: Dynamic,
  decoder: decode.Decoder(value),
) -> Result(value, sdk_http_api.Failure) {
  decode.run(raw, decoder)
  |> result.replace_error(sdk_http_api.invalid(
    "request fields have invalid values",
  ))
}

fn command_input(raw: Dynamic) -> Result(Input, sdk_http_api.Failure) {
  use #(fields, arguments) <- result.try(
    decode.run(raw, {
      use fields <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
      use arguments <- decode.field("arguments", decode.dynamic)
      decode.success(#(fields, arguments))
    })
    |> result.replace_error(sdk_http_api.invalid(
      "request fields have invalid values",
    )),
  )
  let stripped =
    dict.insert(fields, dynamic.string("arguments"), dynamic.nil())
    |> dict.to_list
    |> dynamic.properties
  use body <- result.try(decode_wire(
    stripped,
    wire.command_input_request_decoder(),
  ))
  use _ <- result.try(require_nonblank([body.command_id]))
  Ok(CommandInput(body.command_id, arguments, body.client_id))
}

fn message_input(raw: Dynamic) -> Result(Input, sdk_http_api.Failure) {
  decode_wire(
    raw,
    albedo_wire.closed(
      [
        "kind",
        "text",
        "images",
        "pastes",
        "files",
        "client_id",
        "observed_answer",
      ],
      {
        use text <- decode.field("text", decode.string)
        use images <- decode.optional_field(
          "images",
          [],
          decode.list(
            decode.one_of(
              albedo_wire.closed(["mime_type", "data"], {
                use mime_type <- decode.field(
                  "mime_type",
                  bounded_string(256, True),
                )
                use data <- decode.field("data", decode.string)
                decode.success(ImageUpload(mime_type, data))
              }),
              [
                albedo_wire.closed(["upload"], {
                  use id <- decode.field("upload", upload_id())
                  decode.success(UploadReference(id))
                }),
              ],
            ),
          ),
        )
        use pastes <- decode.optional_field(
          "pastes",
          [],
          decode.list(decode.string),
        )
        use client_id <- optional_client_id
        use files <- decode.optional_field(
          "files",
          [],
          decode.list(
            albedo_wire.closed(["name", "data"], {
              use name <- decode.field("name", bounded_string(255, True))
              use data <- decode.field("data", decode.string)
              decode.success(uploads.Upload(name, data))
            }),
          ),
        )
        use observed_answer <- decode.optional_field(
          "observed_answer",
          None,
          decode.map(bounded_string(512, True), Some),
        )
        decode.success(MessageInput(
          text,
          images,
          pastes,
          files,
          client_id,
          observed_answer,
        ))
      },
    ),
  )
  |> result.try(fn(input) {
    case input {
      MessageInput(images:, pastes:, files:, ..) ->
        case
          list.length(images) > max_message_images,
          list.length(pastes) > max_message_pastes,
          list.length(files) > uploads.max_files
        {
          True, _, _ -> Error(at_most(max_message_images, "images"))
          _, True, _ -> Error(at_most(max_message_pastes, "pastes"))
          _, _, True -> Error(at_most(uploads.max_files, "files"))
          False, False, False -> Ok(input)
        }
      _ -> Ok(input)
    }
  })
}

/// only the shape is checked, the clock window errors fall through to success
fn upload_id() -> decode.Decoder(String) {
  use id <- decode.then(decode.string)
  case sdk_http_api.validate_id(id, 0) {
    Error(sdk_http_api.IdentityInvalid) -> decode.failure(id, "UUIDv7")
    _ -> decode.success(id)
  }
}

pub fn upload_references(input: Input) -> List(String) {
  case input {
    MessageInput(images:, ..) ->
      list.filter_map(images, fn(image) {
        case image {
          UploadReference(id) -> Ok(id)
          ImageUpload(..) -> Error(Nil)
        }
      })
    _ -> []
  }
}

fn at_most(limit: Int, what: String) -> sdk_http_api.Failure {
  sdk_http_api.invalid(
    "a message carries at most " <> int.to_string(limit) <> " " <> what,
  )
}

pub fn interrupt(
  req: request.Request(BitArray),
) -> Result(Interrupt, sdk_http_api.Failure) {
  use body <- result.try(sdk_http_api.schema_body(
    req,
    wire.interrupt_request_decoder(),
  ))
  use _ <- result.try(
    require_nonblank(option.values([option.flatten(body.run_id)])),
  )
  case body.run_id, body.through_input_order {
    None, None -> Ok(Current)
    // A run named alone is stopped; no waiting input is cancelled.
    Some(run_id), None -> Ok(Observed(run_id, 0))
    run_id, Some(through) -> Ok(Observed(option.flatten(run_id), through))
  }
}

pub fn input_intent(input: Input) -> json.Json {
  case input {
    MessageInput(text, images, pastes, files, _, observed_answer) -> {
      let message =
        operations.message_intent(
          text,
          pastes,
          list.map(images, fn(image) {
            case image {
              ImageUpload(mime_type, data) ->
                json.object([
                  #("mime_type", json.string(mime_type)),
                  #("data", json.string(data)),
                ])
              UploadReference(id) -> json.object([#("upload", json.string(id))])
            }
          }),
        )
      let intent = case files {
        [] -> message
        _ ->
          json.object([
            #("message", message),
            #(
              "files",
              json.array(files, fn(file) {
                json.object([
                  #("name", json.string(file.name)),
                  #("data", json.string(file.data)),
                ])
              }),
            ),
          ])
      }
      case observed_answer {
        None -> intent
        Some(id) ->
          json.object([
            #("intent", intent),
            #("observed_answer", json.string(id)),
          ])
      }
    }
    ContinueInput(_) -> json.object([#("kind", json.string("continue"))])
    SkillInput(candidate, revision, arguments, _) ->
      json.object([
        #("kind", json.string("skill")),
        #("candidate_id", json.string(candidate)),
        #("catalog_revision", json.string(revision)),
        #("arguments", json.string(arguments)),
      ])
    CommandInput(command, arguments, _) ->
      json.object([
        #("kind", json.string("command")),
        #("command_id", json.string(command)),
        #("arguments", albedo_json.to_json(arguments)),
      ])
    AcpPromptInput(blocks) ->
      json.object([
        #("kind", json.string("acp_prompt")),
        #("blocks", acp.encode_blocks(blocks, albedo_json.to_json)),
      ])
  }
}

pub fn answer(
  outcome: Result(response.Response(mist.ResponseData), sdk_http_api.Failure),
) -> response.Response(mist.ResponseData) {
  case outcome {
    Ok(response) -> response
    Error(failure) -> sdk_http_api.fail(failure)
  }
}

pub fn workspace_failure(failure: location.Failure) -> sdk_http_api.Failure {
  refusal.failure(refusal.workspace(failure))
}

pub fn page_binding(
  req: request.Request(a),
  parameters: List(#(String, String)),
) -> String {
  req.path
  <> "?"
  <> uri.query_to_string(
    list.filter(parameters, fn(pair) { pair.0 != "next" })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) }),
  )
}

pub fn page_cursor(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
) -> Result(Option(String), sdk_http_api.Failure) {
  case list.key_find(parameters, "next") {
    Error(_) -> Ok(None)
    Ok(token) ->
      sdk_http_api.page_state(
        secret,
        page_binding(req, parameters) <> binding,
        token,
      )
      |> result.map(Some)
      |> result.map_error(fn(error) {
        case error {
          sdk_http_api.ContinuationExpired ->
            sdk_http_api.Failure(
              410,
              "continuation_expired",
              "continuation expired",
            )
          sdk_http_api.ContinuationInvalid ->
            sdk_http_api.invalid(
              "continuation does not belong to this resource and query",
            )
        }
      })
  }
}

pub fn page_offset(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
  initial: Int,
) -> Result(Int, sdk_http_api.Failure) {
  use cursor <- result.try(page_cursor(secret, req, parameters, binding))
  case cursor {
    None -> Ok(initial)
    Some(state) ->
      int.parse(state)
      |> result.replace_error(sdk_http_api.invalid("invalid continuation"))
  }
}

/// The page token to include in a generated response.
pub fn continuation_token(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
  state: Int,
) -> String {
  sdk_http_api.page_token(
    secret,
    page_binding(req, parameters) <> binding,
    int.to_string(state),
  )
}

/// Translate native admission failures without changing their HTTP meaning.
pub fn native_failure(value: #(Int, String, String)) -> sdk_http_api.Failure {
  sdk_http_api.Failure(value.0, value.1, value.2)
}
