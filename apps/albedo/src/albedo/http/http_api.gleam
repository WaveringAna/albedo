//// Protocol 3 HTTP admission and wire values. Domain owners decide effects;
//// this module validates client syntax for session creation, input, ACP
//// attachment, and paging. The shared failure, reply, and request decoding
//// contract lives in `albedo_sdk/http_api`.

import albedo/assembly/acp/acp
import albedo/platform/refusal
import albedo/records/attachments/uploads
import albedo/records/storage/operations
import albedo/session/session/creation
import albedo_bytes/scalars
import albedo_clock
import albedo_http
import albedo_json
import albedo_model
import albedo_sdk/context_limits
import albedo_sdk/editor_mcp
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/prompts
import gleam/bit_array
import gleam/bool
import gleam/crypto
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

/// Catalog entries have an individual limit as well as the page budget.
pub fn bounded_catalog(
  values: List(json.Json),
  budget: Int,
) -> Result(List(json.Json), sdk_http_api.Failure) {
  sdk_http_api.bounded_prefix(
    values,
    budget,
    fn(value) {
      let bytes = sdk_http_api.encoded_size(value)
      case bytes > 65_536 {
        True ->
          Error(sdk_http_api.Failure(
            503,
            "catalog_item_unavailable",
            "catalog item exceeds its encoded size limit",
          ))
        False -> Ok(#(value, bytes + 1))
      }
    },
    [],
  )
  |> result.map(fn(items) { list.map(items, fn(item) { item.1 }) })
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
  let digits = case bit_array_split_once(line, <<";">>) {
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
        bit_array_split_once(line, <<":">>) |> result.replace_error(Malformed),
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
  case bit_array_split_once(buffered, <<13, 10>>) {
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

/// The parts of `bytes` before and after the first `separator`.
fn bit_array_split_once(
  bytes: BitArray,
  separator: BitArray,
) -> Result(#(BitArray, BitArray), Nil) {
  use #(at, length) <- result.try(binary_match(bytes, separator))
  case bytes {
    <<before:bytes-size(at), _:bytes-size(length), after:bytes>> ->
      Ok(#(before, after))
    _ -> Error(Nil)
  }
}

/// `binary:match`: the position and length of the first match.
fn binary_match(
  bytes: BitArray,
  pattern: BitArray,
) -> Result(#(Int, Int), Nil) {
  let found = erlang_binary_match(bytes, pattern)
  case decode.run(found, decode.at([0], decode.int)) {
    Ok(at) -> Ok(#(at, bit_array.byte_size(pattern)))
    Error(_) -> Error(Nil)
  }
}

@external(erlang, "binary", "match")
fn erlang_binary_match(bytes: BitArray, pattern: BitArray) -> Dynamic

/// The bytes mist buffered past the request head and a reader for more, for
/// a request whose body mist has not started reading.
@external(erlang, "albedo_http_api", "body_source")
fn body_source(
  connection: mist.Connection,
) -> Result(#(BitArray, fn(Int, Int) -> Result(BitArray, Dynamic)), Nil)

/// A session's compaction window: a positive token count.
pub fn context_window() -> decode.Decoder(Int) {
  use tokens <- decode.then(decode.int)
  case context_limits.is_window(tokens) {
    True -> decode.success(tokens)
    False -> decode.failure(0, "a positive token count")
  }
}

fn nullable_string(
  key: String,
  next: fn(Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  let #(maximum, nonempty) = case key {
    "name" -> #(4096, False)
    "effort" -> #(100, False)
    "assistant_name" -> #(128, False)
    "client_id" -> #(512, False)
    _ -> #(512, True)
  }
  let value = case key {
    "client_id" ->
      decode.map(sdk_http_api.bounded_string(maximum, nonempty), option.Some)
    _ -> decode.optional(sdk_http_api.bounded_string(maximum, nonempty))
  }
  decode.optional_field(key, None, value, next)
}

pub fn creation(
  req: request.Request(BitArray),
) -> Result(creation.Intent, sdk_http_api.Failure) {
  use kind <- result.try(sdk_http_api.body(
    req,
    [
      "kind", "workspace", "name", "provider_profile", "model", "effort",
      "context_window", "cyber_access", "prompts", "assistant_name",
      "source_session_id", "checkpoint_id", "side_question_id", "parent_id",
      "address", "initial_input_id", "task", "client_id", "mcp_servers",
    ],
    decode.field("kind", decode.string, decode.success),
  ))
  case kind {
    "acp" ->
      sdk_http_api.body(req, ["kind", "workspace", "mcp_servers"], {
        use workspace <- decode.field(
          "workspace",
          sdk_http_api.bounded_string(4096, True),
        )
        use servers <- decode.field("mcp_servers", mcp_servers())
        decode.success(creation.AcpSession(workspace, servers, []))
      })
    "new" ->
      sdk_http_api.body(
        req,
        [
          "kind", "workspace", "name", "provider_profile", "model", "effort",
          "context_window", "cyber_access", "prompts", "assistant_name",
        ],
        {
          use workspace <- decode.field(
            "workspace",
            sdk_http_api.bounded_string(4096, True),
          )
          use name <- nullable_string("name")
          use provider <- nullable_string("provider_profile")
          use model <- nullable_string("model")
          use effort <- nullable_string("effort")
          use window <- decode.optional_field(
            "context_window",
            None,
            decode.optional(context_window()),
          )
          use prompt_values <- decode.optional_field(
            "prompts",
            None,
            decode.optional(prompts.decoder()),
          )
          use assistant_name <- nullable_string("assistant_name")
          use cyber_access <- decode.optional_field(
            "cyber_access",
            None,
            decode.optional(
              decode.string
              |> decode.then(fn(value) {
                case value {
                  "daybreak_blue" -> decode.success(value)
                  _ ->
                    decode.failure(
                      value,
                      "cyber_access must be daybreak_blue or null",
                    )
                }
              }),
            ),
          )
          decode.success(creation.NewSession(
            workspace,
            name,
            provider,
            model,
            effort,
            window,
            cyber_access,
            prompt_values,
            assistant_name,
          ))
        },
      )
    "side_question" ->
      sdk_http_api.body(
        req,
        ["kind", "source_session_id", "side_question_id", "name"],
        {
          use source <- decode.field(
            "source_session_id",
            sdk_http_api.bounded_string(512, True),
          )
          use question <- decode.field(
            "side_question_id",
            sdk_http_api.bounded_string(512, True),
          )
          use name <- nullable_string("name")
          decode.success(creation.SideQuestionSession(
            source,
            question,
            name,
            None,
          ))
        },
      )
    "fork" ->
      sdk_http_api.body(
        req,
        ["kind", "source_session_id", "checkpoint_id", "name"],
        {
          use source <- decode.field(
            "source_session_id",
            sdk_http_api.bounded_string(512, True),
          )
          use checkpoint <- decode.field(
            "checkpoint_id",
            sdk_http_api.bounded_string(512, True),
          )
          use name <- nullable_string("name")
          decode.success(creation.ForkSession(source, checkpoint, name))
        },
      )
    "child" ->
      sdk_http_api.body(
        req,
        [
          "kind",
          "parent_id",
          "address",
          "name",
          "initial_input_id",
          "task",
          "model",
          "effort",
          "prompts",
          "assistant_name",
        ],
        {
          use parent <- decode.field(
            "parent_id",
            sdk_http_api.bounded_string(512, True),
          )
          use address <- decode.field(
            "address",
            sdk_http_api.bounded_string(512, True),
          )
          use name <- decode.field(
            "name",
            sdk_http_api.bounded_string(4096, False),
          )
          use input_id <- decode.field(
            "initial_input_id",
            sdk_http_api.bounded_string(512, True),
          )
          use task <- decode.field("task", decode.string)
          use model <- nullable_string("model")
          use effort <- nullable_string("effort")
          use prompt_values <- decode.optional_field(
            "prompts",
            None,
            decode.optional(prompts.decoder()),
          )
          use assistant_name <- nullable_string("assistant_name")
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
      )
    _ -> Error(sdk_http_api.invalid("unknown session creation kind"))
  }
}

pub fn acp_attach(
  req: request.Request(BitArray),
) -> Result(AcpAttach, sdk_http_api.Failure) {
  sdk_http_api.body(req, ["workspace", "mcp_servers"], {
    use workspace <- decode.field(
      "workspace",
      sdk_http_api.bounded_string(4096, True),
    )
    use servers <- decode.field("mcp_servers", mcp_servers())
    decode.success(AcpAttach(workspace, servers))
  })
}

/// The ACP attachment token header, as the digest the daemon keeps.
pub fn attachment_token(
  req: request.Request(a),
) -> Result(Option(acp.Digest), sdk_http_api.Failure) {
  case request.get_header(req, "albedo-attachment-token") {
    Error(_) -> Ok(None)
    Ok(token) ->
      acp.digest(token)
      |> result.map(Some)
      |> result.replace_error(sdk_http_api.invalid(
        "attachment token is malformed",
      ))
  }
}

pub fn require_attachment_token(
  req: request.Request(a),
) -> Result(acp.Digest, sdk_http_api.Failure) {
  use token <- result.try(attachment_token(req))
  option.to_result(
    token,
    sdk_http_api.Failure(
      400,
      "attachment_token_required",
      "an attachment token is required",
    ),
  )
}

fn mcp_servers() -> decode.Decoder(List(editor_mcp.McpServer)) {
  use servers <- decode.then(
    decode.list(decode.one_of(mcp_stdio(), or: [mcp_http()])),
  )
  case list.length(servers) <= 32 {
    True -> decode.success(servers)
    False -> decode.failure(servers, "bounded MCP servers")
  }
}

fn mcp_stdio() -> decode.Decoder(editor_mcp.McpServer) {
  sdk_http_api.object(["name", "command", "args", "env"], {
    use name <- decode.field("name", mcp_name())
    use command <- decode.field(
      "command",
      sdk_http_api.bounded_string(4096, True),
    )
    use args <- decode.field(
      "args",
      decode.list(sdk_http_api.bounded_string(32_768, False)),
    )
    use env <- decode.field(
      "env",
      decode.list(
        sdk_http_api.object(["name", "value"], {
          use name <- decode.field("name", env_name())
          use value <- decode.field(
            "value",
            sdk_http_api.bounded_string(32_768, False),
          )
          decode.success(editor_mcp.EnvVariable(name, value))
        }),
      ),
    )
    let server = editor_mcp.McpServer(name, command, args, env)
    case list.length(args) <= 256 && list.length(env) <= 128 {
      True -> decode.success(server)
      False -> decode.failure(server, "bounded MCP stdio server")
    }
  })
}

fn mcp_http() -> decode.Decoder(editor_mcp.McpServer) {
  sdk_http_api.object(["name", "type", "url", "headers"], {
    use name <- decode.field("name", mcp_name())
    use kind <- decode.field("type", decode.string)
    use url <- decode.field(
      "url",
      sdk_http_api.bounded_string(editor_mcp.max_url_bytes, True),
    )
    use headers <- decode.field(
      "headers",
      decode.list(
        sdk_http_api.object(["name", "value"], {
          use name <- decode.field(
            "name",
            sdk_http_api.bounded_string(128, True),
          )
          use value <- decode.field(
            "value",
            sdk_http_api.bounded_string(32_768, False),
          )
          decode.success(editor_mcp.Header(name, value))
        }),
      ),
    )
    let server = editor_mcp.HttpServer(name, url, headers)
    case kind == "http" && list.length(headers) <= 128 {
      True -> decode.success(server)
      False -> decode.failure(server, "bounded MCP HTTP server")
    }
  })
}

fn mcp_name() -> decode.Decoder(String) {
  use name <- decode.then(decode.string)
  let length = string.code_unit_size(name)
  case
    length >= 1
    && length <= 64
    && string.to_graphemes(name)
    |> list.all(fn(char) {
      string.contains(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
        char,
      )
    })
  {
    True -> decode.success(name)
    False -> decode.failure(name, "MCP server name")
  }
}

fn env_name() -> decode.Decoder(String) {
  use name <- decode.then(decode.string)
  let chars = string.to_graphemes(name)
  let word = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
  case chars {
    [first, ..rest] ->
      case
        string.contains(word, first)
        && list.length(chars) <= 128
        && list.all(rest, fn(char) {
          string.contains(word <> "0123456789", char)
        })
      {
        True -> decode.success(name)
        False -> decode.failure(name, "environment variable name")
      }
    [] -> decode.failure(name, "environment variable name")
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
    decode.optional(sdk_http_api.bounded_string(maximum, False)),
    next,
  )
}

fn optional_dynamic(
  key: String,
  next: fn(Option(Dynamic)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(key, None, decode.map(decode.dynamic, Some), next)
}

fn acp_blocks() -> decode.Decoder(List(acp.Block)) {
  use blocks <- decode.then(
    decode.list({
      use kind <- decode.field("type", decode.string)
      case kind {
        "text" ->
          sdk_http_api.object(["type", "text", "annotations", "meta"], {
            use text <- decode.field(
              "text",
              sdk_http_api.bounded_string(1_048_576, False),
            )
            use annotations <- optional_dynamic("annotations")
            use meta <- optional_dynamic("meta")
            decode.success(acp.TextBlock(text, annotations, meta))
          })
        "image" ->
          sdk_http_api.object(
            ["type", "mime_type", "data", "uri", "annotations", "meta"],
            {
              use mime_type <- decode.field(
                "mime_type",
                sdk_http_api.bounded_string(256, True),
              )
              use data <- decode.field(
                "data",
                sdk_http_api.bounded_string(
                  albedo_model.max_image_encoded_bytes,
                  True,
                ),
              )
              use uri <- optional_text("uri", 8192)
              use annotations <- optional_dynamic("annotations")
              use meta <- optional_dynamic("meta")
              decode.success(acp.ImageBlock(
                mime_type,
                data,
                uri,
                annotations,
                meta,
              ))
            },
          )
        "resource" ->
          sdk_http_api.object(["type", "resource", "annotations", "meta"], {
            use resource <- decode.field("resource", acp_resource())
            use annotations <- optional_dynamic("annotations")
            use meta <- optional_dynamic("meta")
            decode.success(acp.EmbeddedResource(resource, annotations, meta))
          })
        "resource_link" -> acp_resource_link()
        _ -> decode.failure(acp.TextBlock("", None, None), "ACP prompt block")
      }
    }),
  )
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

fn acp_resource_link() -> decode.Decoder(acp.Block) {
  sdk_http_api.object(
    [
      "type", "uri", "name", "title", "description", "mime_type", "size",
      "annotations", "meta",
    ],
    {
      use uri <- decode.field("uri", sdk_http_api.bounded_string(8192, True))
      use name <- decode.field("name", sdk_http_api.bounded_string(4096, False))
      use title <- optional_text("title", 4096)
      use description <- optional_text("description", 16_384)
      use mime_type <- optional_text("mime_type", 256)
      use size <- decode.optional_field(
        "size",
        None,
        decode.optional({
          use size <- decode.then(decode.int)
          case size >= 0 {
            True -> decode.success(size)
            False -> decode.failure(0, "nonnegative resource size")
          }
        }),
      )
      let path_decoder =
        decode.then(decode.success(acp.file_path(uri)), fn(path) {
          case path {
            Ok(path) -> decode.success(path)
            Error(_) -> decode.failure(None, "valid resource URI")
          }
        })
      use path <- decode.then(path_decoder)
      use annotations <- optional_dynamic("annotations")
      use meta <- optional_dynamic("meta")
      decode.success(acp.ResourceLink(
        uri,
        name,
        title,
        description,
        mime_type,
        size,
        path,
        annotations,
        meta,
      ))
    },
  )
}

fn acp_resource() -> decode.Decoder(acp.Resource) {
  sdk_http_api.object(["uri", "mime_type", "text", "blob", "meta"], {
    use uri <- decode.field("uri", sdk_http_api.bounded_string(8192, True))
    use mime_type <- decode.optional_field(
      "mime_type",
      None,
      decode.optional(sdk_http_api.bounded_string(256, False)),
    )
    let payload =
      decode.map(sdk_http_api.bounded_string(1_048_576, False), Some)
    use text <- decode.optional_field("text", None, payload)
    use blob <- decode.optional_field("blob", None, payload)
    use meta <- decode.optional_field(
      "meta",
      None,
      decode.map(decode.dynamic, Some),
    )
    let invalid =
      decode.failure(
        acp.Resource(uri, mime_type, acp.ResourceText(""), meta),
        "embedded resource with exactly one text or base64 blob payload",
      )
    case text, blob {
      Some(text), None ->
        decode.success(acp.Resource(
          uri,
          mime_type,
          acp.ResourceText(text),
          meta,
        ))
      None, Some(blob) ->
        case bit_array.base64_decode(blob) {
          Ok(bytes) ->
            case
              bit_array.base64_encode(bytes, True) == blob
              || bit_array.base64_encode(bytes, False) == blob
            {
              True ->
                decode.success(acp.Resource(
                  uri,
                  mime_type,
                  acp.ResourceBlob(blob),
                  meta,
                ))
              False -> invalid
            }
          Error(_) -> invalid
        }
      _, _ -> invalid
    }
  })
}

pub fn input(
  req: request.Request(BitArray),
) -> Result(Input, sdk_http_api.Failure) {
  use kind <- result.try(sdk_http_api.body(
    req,
    [
      "kind", "text", "images", "pastes", "files", "client_id", "candidate_id",
      "catalog_revision", "arguments", "command_id", "blocks", "observed_answer",
    ],
    decode.field("kind", decode.string, decode.success),
  ))
  case kind {
    "acp_prompt" ->
      sdk_http_api.body(req, ["kind", "blocks"], {
        use blocks <- decode.field("blocks", acp_blocks())
        decode.success(AcpPromptInput(blocks))
      })
    "message" -> message_input(req)
    "continue" ->
      sdk_http_api.body(req, ["kind", "client_id"], {
        use client_id <- nullable_string("client_id")
        decode.success(ContinueInput(client_id))
      })
    "skill" ->
      sdk_http_api.body(
        req,
        ["kind", "candidate_id", "catalog_revision", "arguments", "client_id"],
        {
          use candidate <- decode.field(
            "candidate_id",
            sdk_http_api.bounded_string(512, True),
          )
          use revision <- decode.field(
            "catalog_revision",
            sdk_http_api.bounded_string(512, True),
          )
          use arguments <- decode.field("arguments", decode.string)
          use client_id <- nullable_string("client_id")
          decode.success(SkillInput(candidate, revision, arguments, client_id))
        },
      )
    "command" ->
      sdk_http_api.body(req, ["kind", "command_id", "arguments", "client_id"], {
        use command_id <- decode.field(
          "command_id",
          sdk_http_api.bounded_string(512, True),
        )
        use arguments <- decode.field("arguments", decode.dynamic)
        use client_id <- nullable_string("client_id")
        decode.success(CommandInput(command_id, arguments, client_id))
      })
    _ -> Error(sdk_http_api.invalid("unknown input kind"))
  }
}

fn message_input(
  req: request.Request(BitArray),
) -> Result(Input, sdk_http_api.Failure) {
  sdk_http_api.body(
    req,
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
            sdk_http_api.object(["mime_type", "data"], {
              use mime_type <- decode.field(
                "mime_type",
                sdk_http_api.bounded_string(256, True),
              )
              use data <- decode.field("data", decode.string)
              decode.success(ImageUpload(mime_type, data))
            }),
            [
              sdk_http_api.object(["upload"], {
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
      use client_id <- nullable_string("client_id")
      use files <- decode.optional_field(
        "files",
        [],
        decode.list(
          sdk_http_api.object(["name", "data"], {
            use name <- decode.field(
              "name",
              sdk_http_api.bounded_string(255, True),
            )
            use data <- decode.field("data", decode.string)
            decode.success(uploads.Upload(name, data))
          }),
        ),
      )
      use observed_answer <- decode.optional_field(
        "observed_answer",
        None,
        decode.map(sdk_http_api.bounded_string(512, True), Some),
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
  sdk_http_api.body(req, ["run_id", "through_input_order"], {
    use run_id <- decode.optional_field(
      "run_id",
      None,
      decode.optional(sdk_http_api.bounded_string(512, True))
        |> decode.map(Some),
    )
    use through <- decode.optional_field(
      "through_input_order",
      None,
      decode.int |> decode.map(Some),
    )
    decode.success(#(run_id, through))
  })
  |> result.try(fn(fields) {
    case fields {
      #(None, None) -> Ok(Current)
      // A run named alone is stopped; no waiting input is cancelled.
      #(Some(run_id), None) -> Ok(Observed(run_id, 0))
      #(run_id, Some(through))
        if through >= 0 && through <= 9_007_199_254_740_991
      -> Ok(Observed(option.flatten(run_id), through))
      #(_, Some(_)) ->
        Error(sdk_http_api.invalid("input order is outside its allowed range"))
    }
  })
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

pub fn json_parameters(
  req: request.Request(a),
  allowed: List(String),
) -> Result(List(#(String, String)), sdk_http_api.Failure) {
  use _ <- result.try(sdk_http_api.accepts_json(req))
  sdk_http_api.parameters(req, allowed)
}

pub fn limit_parameter(
  parameters: List(#(String, String)),
  default: Int,
) -> Result(Int, sdk_http_api.Failure) {
  sdk_http_api.limit_parameter(parameters, default, 200)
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

pub fn continuation(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
  state: Int,
) -> json.Json {
  json.string(continuation_token(secret, req, parameters, binding, state))
}

/// The page token `continuation` encodes, for a response built from
/// generated `albedo_wire` records.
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

pub fn boolean_parameter(
  parameters: List(#(String, String)),
  name: String,
) -> Result(Option(Bool), sdk_http_api.Failure) {
  case list.key_find(parameters, name) {
    Error(_) -> Ok(None)
    Ok("true") -> Ok(Some(True))
    Ok("false") -> Ok(Some(False))
    Ok(_) -> Error(sdk_http_api.invalid(name <> " must be true or false"))
  }
}

/// Translate native admission failures without changing their HTTP meaning.
pub fn native_failure(value: #(Int, String, String)) -> sdk_http_api.Failure {
  sdk_http_api.Failure(value.0, value.1, value.2)
}
