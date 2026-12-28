//// Amazon Bedrock ConverseStream requests. Durable Converse detail blocks take
//// precedence over the portable chat projection, so signatures and opaque
//// reasoning survive tool steps and process restarts.

import albedo_anthropic/refusal
import albedo_ext_bedrock/converse_http
import albedo_ext_bedrock/converse_stream
import albedo_ext_bedrock/fast
import albedo_ext_bedrock/generated/converse as cw
import albedo_ext_bedrock/generated/unreferenced as sub
import albedo_ext_bedrock/reasoning
import albedo_ext_bedrock/wire
import albedo_model as types
import albedo_model/replay
import albedo_openai
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// Send Converse with binary framing and the model's matching reducer.
pub fn stream_for_mode(
  authenticate: fn() -> Result(wire.Auth, types.Error),
  base_url: String,
  now: Int,
  request: types.Request,
  fast: Bool,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use exchange <- result.try(encode_exchange(
    authenticate,
    base_url,
    now,
    request,
    True,
    fast,
  ))
  converse_http.exchange(
    exchange,
    converse_stream.reducer_for_model(request.model),
    on_event,
  )
}

pub fn encode(
  auth: wire.Auth,
  base_url: String,
  now: Int,
  request: types.Request,
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_for_operation(auth, base_url, now, request, True)
}

pub fn encode_for_operation(
  auth: wire.Auth,
  base_url: String,
  now: Int,
  request: types.Request,
  streaming: Bool,
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_exchange(fn() { Ok(auth) }, base_url, now, request, streaming, False)
}

/// The session opt-in is explicit and validated before authentication/signing.
pub fn encode_for_mode(
  auth: wire.Auth,
  base_url: String,
  now: Int,
  request: types.Request,
  fast_mode: Bool,
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_exchange(fn() { Ok(auth) }, base_url, now, request, True, fast_mode)
}

fn encode_exchange(
  authenticate: fn() -> Result(wire.Auth, types.Error),
  base_url: String,
  now: Int,
  request: types.Request,
  streaming: Bool,
  fast_mode: Bool,
) -> Result(albedo_openai.Exchange, types.Error) {
  use #(host, region, service) <- result.try(target(base_url))
  use _ <- result.try(fast.validate(base_url, request, fast_mode))
  use body_tree <- result.try(encode_body_for_mode(request, fast_mode))
  use auth <- result.try(authenticate())
  let path = operation_path(request.model, streaming)
  let body = string_tree.to_string(body_tree)
  use auth_headers <- result.try(case auth {
    wire.Bearer(key) ->
      case key == "" || unsafe(key) {
        True -> Error(types.InvalidRequest("invalid Bedrock bearer token"))
        False ->
          Ok([
            #("content-type", "application/json"),
            #("authorization", "Bearer " <> key),
          ])
      }
    wire.SigV4(credentials) ->
      Ok(wire.signed_headers(
        credentials,
        method: "POST",
        region:,
        service:,
        host:,
        path:,
        body:,
        at: now,
      ))
  })
  Ok(albedo_openai.Exchange(
    "https://" <> host <> path,
    [
      // SigV4 owns its signed content-type; bearer headers add it once.
      #("accept", case streaming {
        True -> "application/vnd.amazon.eventstream"
        False -> "application/json"
      }),
      ..auth_headers
    ],
    body_tree,
    120_000,
    None,
    8 * 1024 * 1024,
    False,
    refusal: refusal.http,
  ))
}

pub fn target(
  base_url: String,
) -> Result(#(String, String, String), types.Error) {
  use target <- result.try(wire.target(base_url))
  case target.2 {
    "bedrock" -> Ok(target)
    _ ->
      Error(types.InvalidRequest(
        "Converse requires a bedrock-runtime endpoint; mantle does not support Converse",
      ))
  }
}

/// `text` as one URI-escaped HTTP path segment, ARN slashes included.
pub fn path_segment(text: String) -> String {
  encode_segment(bit_array.from_string(text), [])
}

/// Encode the model id as one HTTP path segment, including ARN slashes.
pub fn model_path(model: String) -> String {
  operation_path(model, True)
}

fn operation_path(model: String, streaming: Bool) -> String {
  "/model/"
  <> encode_segment(bit_array.from_string(model), [])
  <> case streaming {
    True -> "/converse-stream"
    False -> "/converse"
  }
}

fn encode_segment(bytes: BitArray, parts: List(String)) -> String {
  case bytes {
    <<byte:8, rest:bytes>> ->
      encode_segment(rest, [encode_segment_byte(byte), ..parts])
    _ -> parts |> list.reverse |> string.concat
  }
}

fn encode_segment_byte(byte: Int) -> String {
  case is_unreserved_byte(byte) {
    True -> bit_array.to_string(<<byte:8>>) |> result.unwrap("")
    False -> "%" <> string.uppercase(bit_array.base16_encode(<<byte:8>>))
  }
}

fn is_unreserved_byte(byte: Int) -> Bool {
  is_ascii_alnum(byte) || byte == 45 || byte == 46 || byte == 95 || byte == 126
}

fn is_ascii_alnum(byte: Int) -> Bool {
  byte >= 65
  && byte <= 90
  || byte >= 97
  && byte <= 122
  || byte >= 48
  && byte <= 57
}

/// Check only transcript replay compatibility using the encoder's existing
/// portable/native rules. Empty history is valid; controls, tools, credentials,
/// and request limits are not part of selecting a model.
pub fn validate_replay(
  model: String,
  input: List(types.Input),
) -> Result(Nil, types.Error) {
  list.try_fold(input, [], fn(acc, item) { add(acc, item, model) })
  |> result.replace(Nil)
}

pub fn encode_body(request: types.Request) -> Result(StringTree, types.Error) {
  encode_body_for_mode(request, False)
}

fn encode_body_for_mode(
  request: types.Request,
  fast_mode: Bool,
) -> Result(StringTree, types.Error) {
  use <- bool.guard(
    !valid_model_id(request.model)
      || option.unwrap(request.max_output_tokens, 1) <= 0,
    Error(types.InvalidRequest("invalid Converse model or output token limit")),
  )
  use _ <- result.try(controls(request))
  use reasoning_fields <- result.try(reasoning.additional_fields(request))
  use _ <- result.try(check_images(request))
  use messages <- result.try(request_messages(request))
  use tool_config <- result.try(tools(request))
  // Bedrock's default is the model's maximum.
  let inference_config =
    cw.InferenceConfiguration(
      stop_sequences: case request.options.stop {
        [] -> None
        stops -> Some(stops)
      },
      top_p: request.options.top_p,
      temperature: request.options.temperature,
      max_tokens: request.max_output_tokens,
    )
  let performance_config = case fast_mode {
    True -> Some(cw.PerformanceConfig(latency: "optimized"))
    False -> None
  }
  cw.ConverseRequest(
    performance_config:,
    additional_model_request_fields: reasoning_fields,
    tool_config:,
    system: system_blocks(request),
    messages:,
    inference_config:,
  )
  |> cw.encode_converse_request
  |> json.to_string_tree
  |> Ok
}

fn check_images(request: types.Request) -> Result(Nil, types.Error) {
  let images =
    list.flat_map(request.input, fn(input) {
      case input {
        types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
        _ -> []
      }
    })
  use <- bool.guard(
    list.length(images) > 20
      || list.any(images, fn(image) {
      let #(_, width, height, bytes) = types.image_meta(image)
      width > 8000 || height > 8000 || bytes > 3_932_160
    }),
    Error(types.InvalidRequest(
      "Converse images exceed 20 images, 8000px, or 3.75MiB limits",
    )),
  )
  Ok(Nil)
}

/// The Converse `messages` of a request, which must have some.
fn request_messages(
  request: types.Request,
) -> Result(List(cw.Message), types.Error) {
  use messages <- result.try(
    list.try_fold(request.input, [], fn(acc, input) {
      add(acc, input, request.model)
    }),
  )
  use <- bool.guard(
    messages == [],
    Error(types.InvalidRequest("Converse requires messages")),
  )
  Ok(list.reverse(messages))
}

fn system_blocks(
  request: types.Request,
) -> Option(List(cw.SystemContentBlock)) {
  case request.instructions {
    Some(text) if text != "" -> Some([cw.SystemContentBlock(text:)])
    _ -> None
  }
}

/// The input of Bedrock's CountTokens operation for a Converse request: its
/// messages, system prompt and tools, none of its inference settings.
pub fn count_input(request: types.Request) -> Result(Json, types.Error) {
  use <- bool.guard(
    !valid_model_id(request.model),
    Error(types.InvalidRequest("invalid Converse model")),
  )
  use _ <- result.try(controls(request))
  use _ <- result.try(check_images(request))
  use messages <- result.try(request_messages(request))
  use tool_config <- result.map(tools(request))
  sub.encode_converse_count_input(
    sub.ConverseCountInput(converse: sub.ConverseCountBody(
      messages:,
      system: system_blocks(request),
      tool_config:,
    )),
  )
}

fn controls(request: types.Request) -> Result(Nil, types.Error) {
  let options = request.options
  case options.format, options.parallel_tool_calls {
    Some(_), _ ->
      Error(types.Unsupported(
        "Converse structured output requires a model-specific mapping",
      ))
    _, Some(_) ->
      Error(types.Unsupported(
        "Converse parallel_tool_calls is not a portable control",
      ))
    _, _ ->
      case options.temperature, options.top_p {
        Some(t), _ if t <. 0.0 || t >. 1.0 ->
          Error(types.InvalidRequest(
            "Converse temperature must be between 0 and 1",
          ))
        _, Some(p) if p <. 0.0 || p >. 1.0 ->
          Error(types.InvalidRequest("Converse top_p must be between 0 and 1"))
        _, _ -> Ok(Nil)
      }
  }
}

fn tools(
  request: types.Request,
) -> Result(Option(cw.ToolConfiguration), types.Error) {
  case request.options.tool_choice, request.tools {
    Some(types.NoTool), _ -> Ok(None)
    None, [] | Some(types.AutoTool), [] -> Ok(None)
    _, [] -> Error(types.InvalidRequest("Converse tool choice requires tools"))
    choice, tools -> {
      use specs <- result.try(list.try_map(tools, tool_block))
      use tool_choice <- result.try(tool_choice_value(
        request.model,
        choice,
        tools,
      ))
      Ok(Some(cw.ToolConfiguration(tools: specs, tool_choice:)))
    }
  }
}

fn tool_choice_value(
  model: String,
  choice: Option(types.ToolChoice),
  tools: List(types.Tool),
) -> Result(Option(cw.ToolChoice), types.Error) {
  case choice {
    None | Some(types.NoTool) -> Ok(None)
    Some(types.AutoTool) ->
      Ok(Some(cw.ToolChoiceAutoToolChoice(cw.AutoToolChoice(cw.EmptyObject))))
    Some(types.AnyTool) ->
      forced_choice(
        model,
        cw.ToolChoiceAnyToolChoice(cw.AnyToolChoice(cw.EmptyObject)),
      )
    Some(types.NamedTool(name)) -> {
      use <- bool.guard(
        !list.any(tools, fn(tool) { tool.name == name }),
        Error(types.InvalidRequest("unknown named Converse tool")),
      )
      forced_choice(
        model,
        cw.ToolChoiceSpecificToolChoice(
          cw.SpecificToolChoice(cw.SpecificToolName(name)),
        ),
      )
    }
  }
}

fn forced_choice(
  model: String,
  choice: cw.ToolChoice,
) -> Result(Option(cw.ToolChoice), types.Error) {
  use <- bool.guard(
    when: !string.contains(model, "anthropic.claude")
      && !string.contains(model, "amazon.nova"),
    return: Error(types.Unsupported(
      "forced Converse tool choice is supported here only for Claude and Nova",
    )),
  )
  Ok(Some(choice))
}

// As in the Claude/Messages adapter, strict is a provider-specific hint,
// not a guarantee of Converse enforcement. Keep the input schema unchanged;
// do not claim model-specific strict support or rewrite schema constraints.
fn tool_block(tool: types.Tool) -> Result(cw.ToolEntry, types.Error) {
  use root <- result.try(
    json.parse(json.to_string(tool.parameters), sub.root_schema_type_decoder())
    |> result.replace_error(types.InvalidRequest(
      "Converse tool schema needs a root object type",
    )),
  )
  use <- bool.guard(
    root.type_ != "object",
    Error(types.InvalidRequest("Converse tool schema must have type object")),
  )
  Ok(
    cw.ToolEntry(tool_spec: cw.ToolSpecification(
      name: tool.name,
      description: tool.description,
      input_schema: cw.ToolInputSchema(json: tool.parameters),
    )),
  )
}

fn add(
  acc: List(cw.Message),
  input: types.Input,
  model: String,
) -> Result(List(cw.Message), types.Error) {
  case input {
    types.User(text) -> Ok(push(acc, "user", [text_block(text)]))
    types.Assistant(text) -> Ok(push(acc, "assistant", [text_block(text)]))
    types.UserImage(text, images) ->
      Ok(push(
        acc,
        "user",
        list.append(
          case text {
            "" -> []
            _ -> [text_block(text)]
          },
          list.map(images, fn(image) {
            cw.ContentBlockImageBlock(image_block(image))
          }),
        ),
      ))
    types.ToolOutput(id, output, images) ->
      Ok(
        push(acc, "user", [
          cw.ContentBlockToolResultBlock(
            cw.ToolResultBlock(
              cw.ToolResultContent(tool_use_id: id, content: [
                cw.ToolResultContentBlockTextBlock(cw.TextBlock(output)),
                ..list.map(images, fn(image) {
                  cw.ToolResultContentBlockImageBlock(image_block(image))
                })
              ]),
            ),
          ),
        ]),
      )
    types.Replay(item) -> {
      use blocks <- result.try(replay_blocks(item, model))
      Ok(push(acc, "assistant", blocks))
    }
  }
}

fn replay_blocks(
  item: types.ReplayItem,
  model: String,
) -> Result(List(cw.ContentBlock), types.Error) {
  use <- bool.guard(
    types.replay_protocol(item) != types.ChatCompletions,
    Error(types.InvalidRequest("cannot replay output across protocols")),
  )
  use message <- result.try(
    types.inspect_item(item, replay.message_decoder(detail_decoder(model)))
    |> result.replace_error(types.InvalidRequest(
      "invalid Converse assistant replay",
    )),
  )
  case message.details {
    [] -> {
      use calls <- result.map(list.try_map(message.calls, tool_use_block))
      list.append(
        case message.text {
          "" -> []
          text -> [text_block(text)]
        },
        calls,
      )
    }
    [blocks] ->
      Ok(
        list.map(blocks, fn(block) {
          cw.ContentBlockRawBlock(types.encode_value(block))
        }),
      )
    _ -> Error(types.InvalidRequest("multiple Converse replay block envelopes"))
  }
}

fn detail_decoder(model: String) -> decode.Decoder(Option(List(Dynamic))) {
  use kind <- decode.optional_field("type", "", decode.string)
  case kind {
    "bedrock_converse" -> converse_detail_decoder(model)
    _ -> decode.success(None)
  }
}

fn converse_detail_decoder(
  model: String,
) -> decode.Decoder(Option(List(Dynamic))) {
  use envelope <- decode.then(sub.replay_detail_envelope_decoder())
  let origin = option.unwrap(envelope.model, "")
  let blocks = envelope.blocks
  // A turn with no blocks replays as no message at all.
  use <- bool.guard(
    when: !list.all(blocks, valid_replay_block),
    return: decode.failure(
      None,
      "Converse replay blocks must be content unions",
    ),
  )
  use <- bool.guard(
    when: origin == model && origin != "",
    return: decode.success(Some(blocks)),
  )
  use <- bool.guard(
    when: list.all(blocks, portable_block),
    return: decode.success(None),
  )
  decode.failure(
    None,
    "Converse opaque replay requires the exact nonempty origin model id",
  )
}

fn valid_replay_block(block: Dynamic) -> Bool {
  case decode.run(block, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) -> dict.size(fields) == 1
    Error(_) -> False
  }
}

fn portable_block(block: Dynamic) -> Bool {
  case decode.run(block, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) ->
      case dict.to_list(fields) {
        [#("text", text)] -> result.is_ok(decode.run(text, decode.string))
        [#("toolUse", tool)] -> portable_tool_use(tool)
        _ -> False
      }
    Error(_) -> False
  }
}

// Reconstructing a portable tool call must not silently discard native
// metadata. Only the validated client id/name/object-input shape is portable.
fn portable_tool_use(tool: Dynamic) -> Bool {
  case decode.run(tool, cw.tool_use_content_decoder()) {
    Ok(parsed) -> dict.is_empty(parsed.extra_properties)
    Error(_) -> False
  }
}

fn push(
  acc: List(cw.Message),
  role: String,
  blocks: List(cw.ContentBlock),
) -> List(cw.Message) {
  case blocks, acc {
    [], _ -> acc
    _, [cw.Message(last, previous), ..rest] if last == role -> [
      cw.Message(role, list.append(previous, blocks)),
      ..rest
    ]
    _, _ -> [cw.Message(role, blocks), ..acc]
  }
}

fn text_block(text: String) -> cw.ContentBlock {
  cw.ContentBlockTextBlock(cw.TextBlock(text))
}

fn image_block(image: types.Image) -> cw.ImageBlock {
  let #(mime, _, _, _) = types.image_meta(image)
  cw.ImageBlock(cw.ImageContent(
    format: string.replace(mime, "image/", ""),
    source: cw.ImageSource(bytes: types.base64_string(types.image_data(image))),
  ))
}

fn tool_use_block(
  call: types.ToolCall,
) -> Result(cw.ContentBlock, types.Error) {
  use <- bool.guard(
    call.id == "" || call.name == "",
    Error(types.InvalidRequest("Converse replay tool identity is empty")),
  )
  // A call the provider sent with broken or non-object arguments was refused by
  // its tool, and the transcript keeps that result. Replay it with empty input,
  // as the Messages and Gemini encoders do, so it cannot fail every request.
  let input =
    json.parse(call.arguments, decode.dict(decode.string, decode.dynamic))
    |> result.unwrap(dict.new())
  Ok(
    cw.ContentBlockToolUseBlock(
      cw.ToolUseBlock(cw.ToolUseContent(
        tool_use_id: call.id,
        name: call.name,
        input:,
        extra_properties: dict.new(),
      )),
    ),
  )
}

// Dot-only ids are literal URI dot segments even after escaping and can be
// normalized by HTTP clients or SigV4. Do not normalize or trim model ids.
fn valid_model_id(model: String) -> Bool {
  string.trim(model) != ""
  && model != "."
  && model != ".."
  && string.code_unit_size(model) <= 2048
  && list.all(string.to_utf_codepoints(model), fn(codepoint) {
    let value = string.utf_codepoint_to_int(codepoint)
    value > 32 && { value < 127 || value > 159 }
  })
}

fn unsafe(value: String) -> Bool {
  string.contains(value, "\r") || string.contains(value, "\n")
}
