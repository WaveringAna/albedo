//// Anthropic Messages as seen from the client side of the proxy: requests
//// become the same conversation Chat Completions reads (`chat`), and turns
//// and stream events become Messages objects and server-sent events.
////
//// An image block may name a file uploaded through the proxy. Parsing keeps
//// those ids apart (`files`); the caller resolves each to a held picture
//// before the request becomes a completion, so an id the proxy never issued
//// is refused before anything is sent upstream.

import albedo_bytes/ids
import albedo_ext_proxy/chat
import albedo_ext_proxy/request
import albedo_model as types
import albedo_sdk/http_api as api
import albedo_sdk/image
import albedo_sdk/message_content as events
import albedo_wire
import albedo_wire/proxy as wire
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A Messages request as read, before its file ids are resolved.
pub opaque type Request {
  Request(
    requested: String,
    system: Option(String),
    messages: List(Message),
    tools: List(types.Tool),
    stream: Bool,
    limit: Option(Int),
    options: types.Options,
  )
}

type Message {
  User(blocks: List(UserBlock))
  Assistant(text: String, thinking: String, calls: List(types.ToolCall))
}

type UserBlock {
  Text(String)
  Picture(Picture)
  Result(call_id: String, text: String, pictures: List(Picture))
}

/// An image block's source: inline data, or a file uploaded to the proxy.
type Picture {
  Inline(types.Image)
  File(id: String)
}

/// The request in `raw`, or why it is not one the proxy takes.
pub fn parse(raw: Dynamic) -> Result(Request, String) {
  use req <- result.try(request.messages(raw))
  use _ <- result.try(request.nonblank("model", req.model))
  use _ <- result.try(request.token_limit(raw, "max_tokens", req.max_tokens))
  use messages <- result.try(request.indexed(
    req.messages,
    "messages",
    read_message,
  ))
  request.log_unknown(
    "Messages",
    dict.drop(req.extra_properties, ["top_k", "metadata", "service_tier"]),
  )
  use tools <- result.try(request.indexed(
    option.unwrap(req.tools, []),
    "tools",
    tool,
  ))
  use options <- result.try(options(req))
  Ok(Request(
    req.model,
    system(req.system),
    messages,
    tools,
    option.unwrap(req.stream, False),
    req.max_tokens,
    options,
  ))
}

/// The profile the request goes to: the model id up to its first slash.
pub fn profile(request: Request) -> String {
  request.route(request.requested).0
}

/// The ids of the uploaded files the request names, each once.
pub fn files(request: Request) -> List(String) {
  list.flat_map(request.messages, fn(message) {
    case message {
      User(blocks) -> list.flat_map(blocks, block_files)
      Assistant(..) -> []
    }
  })
  |> list.unique
}

fn block_files(block: UserBlock) -> List(String) {
  case block {
    Text(_) -> []
    Picture(picture) -> picture_file(picture)
    Result(pictures:, ..) -> list.flat_map(pictures, picture_file)
  }
}

fn picture_file(picture: Picture) -> List(String) {
  case picture {
    File(id) -> [id]
    Inline(_) -> []
  }
}

/// The request as the proxy's completion, with each file id it names
/// resolved by `held`.
pub fn completion(
  request: Request,
  held: Dict(String, types.Image),
) -> Result(chat.Completion, String) {
  let #(profile, model) = request.route(request.requested)
  use history <- result.try(list.try_map(request.messages, read(_, held)))
  let seed = list.find_map(history, chat.seed) |> result.unwrap("")
  Ok(chat.Completion(
    request.requested,
    profile,
    model,
    types.Request(
      model,
      request.system,
      [],
      request.tools,
      request.limit,
      request.options,
    ),
    history,
    request.stream,
    True,
    profile <> "\n" <> seed,
  ))
}

fn read(
  message: Message,
  held: Dict(String, types.Image),
) -> Result(chat.Read, String) {
  case message {
    Assistant(text, thinking, calls) ->
      chat.assistant_read(text, thinking, calls)
    User(blocks) -> {
      let picture = fn(picture) {
        case picture {
          Inline(image) -> Ok(image)
          File(id) ->
            dict.get(held, id)
            |> result.replace_error("unknown file_id " <> id)
        }
      }
      use outputs <- result.try(
        list.try_map(
          list.filter_map(blocks, fn(block) {
            case block {
              Result(call_id, text, pictures) -> Ok(#(call_id, text, pictures))
              _ -> Error(Nil)
            }
          }),
          fn(output) {
            let #(call_id, text, pictures) = output
            list.try_map(pictures, picture)
            |> result.map(chat.tool_output(call_id, text, _))
          },
        ),
      )
      use images <- result.map(list.try_map(
        list.filter_map(blocks, fn(block) {
          case block {
            Picture(found) -> Ok(found)
            _ -> Error(Nil)
          }
        }),
        picture,
      ))
      let text =
        list.filter_map(blocks, fn(block) {
          case block {
            Text(text) -> Ok(text)
            _ -> Error(Nil)
          }
        })
        |> string.join("\n")
      let said = case text, images {
        "", [] -> []
        text, [] -> [types.User(text)]
        text, images -> [types.UserImage(text, images)]
      }
      chat.portable(list.append(outputs, said))
    }
  }
}

fn system(value: Option(wire.ProxyMessagesRequestSystem)) -> Option(String) {
  let text = case value {
    None -> ""
    Some(wire.ProxyMessagesRequestSystemString(text)) -> text
    Some(wire.ProxyMessagesRequestSystemList(blocks)) ->
      list.map(blocks, fn(block) { block.text }) |> string.join("\n\n")
  }
  case text {
    "" -> None
    _ -> Some(text)
  }
}

fn tool(
  tool: wire.ProxyMessagesTool,
  path: String,
) -> Result(types.Tool, String) {
  use _ <- result.try(request.nonblank(path <> ".name", tool.name))
  Ok(request.tool(
    tool.name,
    tool.description,
    Some(tool.input_schema),
    tool.strict,
  ))
}

fn options(req: wire.ProxyMessagesRequest) -> Result(types.Options, String) {
  use effort <- result.try(request.effort(
    option.then(req.output_config, fn(config) { config.effort }),
    "output_config.effort (reasoning effort)",
  ))
  let parallel = case req.tool_choice {
    Some(wire.ProxyMessagesRequestToolChoice(
      disable_parallel_tool_use: Some(True),
      ..,
    )) -> Some(False)
    _ -> None
  }
  use choice <- result.try(case req.tool_choice {
    None -> Ok(None)
    Some(choice) ->
      case choice.type_ {
        wire.ProxyMessagesRequestToolChoiceTypeAuto -> Ok(Some(types.AutoTool))
        wire.ProxyMessagesRequestToolChoiceTypeAny -> Ok(Some(types.AnyTool))
        wire.ProxyMessagesRequestToolChoiceTypeNone -> Ok(Some(types.NoTool))
        wire.ProxyMessagesRequestToolChoiceTypeTool ->
          case choice.name {
            None | Some("") ->
              Error(request.invalid("tool_choice", "tool choice with a name"))
            Some(name) -> Ok(Some(types.NamedTool(name)))
          }
      }
  })
  Ok(
    types.Options(
      ..types.defaults,
      temperature: req.temperature,
      top_p: req.top_p,
      stop: option.unwrap(req.stop_sequences, []),
      tool_choice: choice,
      parallel_tool_calls: parallel,
      effort:,
    ),
  )
}

fn read_message(
  item: wire.ProxyMessagesItem,
  path: String,
) -> Result(Message, String) {
  case item {
    wire.ProxyMessagesItemUser(wire.ProxyMessagesItemUserContentString(text)) ->
      Ok(User([Text(text)]))
    wire.ProxyMessagesItemAssistant(wire.ProxyMessagesItemAssistantContentString(
      text,
    )) -> Ok(Assistant(text, "", []))
    wire.ProxyMessagesItemUser(wire.ProxyMessagesItemUserContentList(blocks)) ->
      request.indexed(blocks, path <> ".content", user_block)
      |> result.map(User)
    wire.ProxyMessagesItemAssistant(wire.ProxyMessagesItemAssistantContentList(
      blocks,
    )) -> assistant(blocks, path <> ".content")
  }
}

/// A carried turn replays redacted thinking natively. A portable one drops it.
fn assistant(
  blocks: List(wire.ProxyAssistantBlock),
  path: String,
) -> Result(Message, String) {
  let text =
    list.filter_map(blocks, fn(block) {
      case block {
        wire.ProxyAssistantBlockText(value) -> Ok(value.text)
        _ -> Error(Nil)
      }
    })
  let thinking =
    list.filter_map(blocks, fn(block) {
      case block {
        wire.ProxyAssistantBlockThinking(thinking:, ..) -> Ok(thinking)
        _ -> Error(Nil)
      }
    })
  use calls <- result.map(
    request.indexed(blocks, path, fn(block, path) {
      case block {
        wire.ProxyAssistantBlockToolUse(id:, name:, input:, ..) -> {
          use _ <- result.try(request.nonblank(path <> ".id", id))
          use _ <- result.try(request.nonblank(path <> ".name", name))
          Ok(
            Some(types.ToolCall(
              id,
              name,
              json.to_string(types.encode_value(input)),
            )),
          )
        }
        _ -> Ok(None)
      }
    }),
  )
  Assistant(
    string.join(text, "\n"),
    string.join(thinking, "\n"),
    option.values(calls),
  )
}

fn user_block(
  block: wire.ProxyUserBlock,
  path: String,
) -> Result(UserBlock, String) {
  case block {
    wire.ProxyUserBlockText(value) -> Ok(Text(value.text))
    wire.ProxyUserBlockImage(value) ->
      picture(value.source, path <> ".source") |> result.map(Picture)
    wire.ProxyUserBlockToolResult(value) -> {
      use _ <- result.try(request.nonblank(
        path <> ".tool_use_id",
        value.tool_use_id,
      ))
      use #(text, pictures) <- result.map(
        result_content(value.content)
        |> result.replace_error(request.invalid(path <> ".content", "String")),
      )
      let prefix = case value.is_error {
        Some(True) -> "[tool error] "
        _ -> ""
      }
      Result(value.tool_use_id, prefix <> text, pictures)
    }
  }
}

fn result_content(
  content: Option(wire.ProxyMessagesResultContent),
) -> Result(#(String, List(Picture)), String) {
  case content {
    None -> Ok(#("", []))
    Some(wire.ProxyMessagesResultContentString(text)) -> Ok(#(text, []))
    Some(wire.ProxyMessagesResultContentList(parts)) -> {
      use #(texts, pictures) <- result.map(list.try_fold(
        parts,
        #([], []),
        result_part,
      ))
      #(string.join(list.reverse(texts), "\n"), list.reverse(pictures))
    }
  }
}

fn result_part(
  acc: #(List(String), List(Picture)),
  part: wire.ProxyMessagesResultContentListValueItem,
) -> Result(#(List(String), List(Picture)), String) {
  let #(texts, pictures) = acc
  case part {
    wire.ProxyMessagesResultContentListValueItemText(block) ->
      Ok(#([block.text, ..texts], pictures))
    wire.ProxyMessagesResultContentListValueItemImage(block) -> {
      use image <- result.map(picture(block.source, "source"))
      #(texts, [image, ..pictures])
    }
  }
}

fn picture(
  source: wire.ProxyMessagesImageSource,
  path: String,
) -> Result(Picture, String) {
  case source {
    wire.ProxyMessagesImageSourceBase64(media_type:, data:) -> {
      use image <- result.try(
        image.from_base64(data) |> result.map_error(request.invalid(path, _)),
      )
      case types.image_meta(image).0 == media_type {
        True -> Ok(Inline(image))
        False -> Error(request.invalid(path, "image data of its media_type"))
      }
    }
    wire.ProxyMessagesImageSourceFile(id) ->
      request.nonblank(path <> ".file_id", id) |> result.replace(File(id))
  }
}

// ---- responses -----------------------------------------------------------

/// A fresh message id.
pub fn id() -> String {
  "msg_" <> int.to_base36(ids.unique_int())
}

/// The whole message a nonstreaming request answers with.
pub fn message(reply: chat.Reply, turn: types.Turn) -> Json {
  let thinking = string.concat(list.map(turn.output, events.thinking_text))
  let text = string.concat(list.map(turn.output, events.output_text))
  let blocks =
    list.flatten([
      case thinking {
        "" -> []
        thinking -> [wire.ProxyAnthropicBlockThinking("", thinking)]
      },
      case text {
        "" -> []
        text -> [wire.ProxyAnthropicBlockText(text)]
      },
      list.map(turn.tool_calls, fn(call) {
        wire.ProxyAnthropicBlockToolUse(
          input(call.arguments),
          call.id,
          call.name,
        )
      }),
    ])
  wire.encode_proxy_anthropic_message(wire.ProxyAnthropicMessage(
    id: reply.id,
    model: reply.model,
    content: list.map(blocks, wire.encode_proxy_anthropic_block),
    stop_reason: stop_reason(turn.finish),
    stop_details: stop_details(turn.finish),
    usage: usage(turn.usage),
    extra_properties: dict.new(),
  ))
}

/// Anthropic requires the input to be an object, even for a malformed call.
fn input(arguments: String) -> Json {
  json.parse(arguments, albedo_wire.extras([]))
  |> result.map(albedo_wire.encode_dict(_, types.encode_value))
  |> result.unwrap(json.object([]))
}

fn stop_reason(finish: types.Finish) -> wire.ProxyAnthropicMessageStopReason {
  case finish {
    types.Complete | types.OtherFinish(_) ->
      wire.ProxyAnthropicMessageStopReasonEndTurn
    types.ToolCalls -> wire.ProxyAnthropicMessageStopReasonToolUse
    types.LengthLimit -> wire.ProxyAnthropicMessageStopReasonMaxTokens
    types.ContentFiltered(..) -> wire.ProxyAnthropicMessageStopReasonRefusal
  }
}

/// Why a filter blocked the reply; null for every other stop reason.
fn stop_details(
  finish: types.Finish,
) -> Option(wire.ProxyAnthropicMessageStopDetails) {
  case finish {
    types.ContentFiltered(category, explanation) ->
      Some(wire.ProxyAnthropicMessageStopDetails(category, explanation))
    _ -> None
  }
}

/// Anthropic counts cache reads and writes apart from `input_tokens`;
/// albedo's input count includes them.
fn usage(usage: Option(types.Usage)) -> wire.ProxyAnthropicMessageUsage {
  let types.Usage(
    input_tokens: input,
    output_tokens: output,
    cached_input_tokens: cached,
    cache_creation_tokens: created,
    ..,
  ) = option.unwrap(usage, empty_usage)
  let cached = option.unwrap(cached, 0)
  let created = option.unwrap(created, 0)
  wire.ProxyAnthropicMessageUsage(
    input_tokens: int.max(0, input - cached - created),
    output_tokens: output,
    cache_read_input_tokens: cached,
    cache_creation_input_tokens: created,
    extra_properties: dict.new(),
  )
}

const empty_usage = types.Usage(0, 0, None, None, None, None, None)

/// An error body in Anthropic's shape, typed by its HTTP status.
pub fn error(status: Int, message: String) -> Json {
  wire.encode_proxy_messages_error(message_error(status, message))
}

fn message_error(status: Int, message: String) -> wire.ProxyMessagesError {
  let kind = case status {
    401 -> "authentication_error"
    403 -> "permission_error"
    404 -> "not_found_error"
    413 -> "request_too_large"
    429 -> "rate_limit_error"
    529 -> "overloaded_error"
    status if status >= 500 -> "api_error"
    _ -> "invalid_request_error"
  }
  wire.ProxyMessagesError(error: wire.ProxyMessagesErrorError(
    type_: kind,
    message: api.scalar_prefix(message, 4096),
  ))
}

// ---- streaming -------------------------------------------------------------

pub type Event =
  wire.ProxyMessageEvent

/// What a streamed reply has sent: whether it opened, the next block index,
/// the open text or thinking block, and its tool_use blocks by the provider's
/// output index. Tool blocks stay open until the turn settles, so a call's
/// arguments can still be completed then. `metered` is the usage the upstream
/// has reported so far, which `message_start` carries.
pub opaque type Stream {
  Stream(
    token: String,
    started: Bool,
    metered: Option(types.Usage),
    next: Int,
    open: Open,
    calls: Dict(Int, Call),
  )
}

type Open {
  Closed
  OpenText(index: Int)
  OpenThinking(index: Int)
}

/// A tool_use block: its index, its id as sent, and the argument text
/// streamed for it so far, newest first.
type Call {
  Call(index: Int, id: String, arguments: List(String))
}

/// Nothing sent yet; the first call will carry `token`.
pub fn stream(token: String) -> Stream {
  Stream(token, False, None, 0, Closed, dict.new())
}

/// Whether any call went out, so its id names the reply's saved turn.
pub fn carries(stream: Stream) -> Bool {
  dict.size(stream.calls) > 0
}

/// `message_start`, unless it was sent. Clients take the size of their
/// conversation from its usage, so it waits for the upstream to answer.
fn opening(stream: Stream, reply: chat.Reply) -> #(Stream, List(Event)) {
  use <- bool.guard(stream.started, #(stream, []))
  #(Stream(..stream, started: True), [message_start(reply, stream.metered)])
}

fn message_start(reply: chat.Reply, metered: Option(types.Usage)) -> Event {
  wire.ProxyMessageEventMessageStart(
    wire.ProxyMessageStart(wire.ProxyMessageStartMessage(
      id: reply.id,
      model: reply.model,
      content: [],
      usage: usage(metered),
    )),
  )
}

/// The events one upstream event shows the client.
pub fn delta(
  stream: Stream,
  reply: chat.Reply,
  event: types.Event,
) -> #(Stream, List(Event)) {
  case event {
    types.Metered(usage, _) -> #(Stream(..stream, metered: Some(usage)), [])
    types.Responded(_)
    | types.RefusalHeaders(..)
    | types.Served(..)
    | types.Billed(_) -> #(stream, [])
    _ -> {
      let #(stream, opened) = opening(stream, reply)
      let #(stream, events) = blocks(stream, event)
      #(stream, list.append(opened, events))
    }
  }
}

/// The block events for one upstream event of an opened reply.
fn blocks(stream: Stream, event: types.Event) -> #(Stream, List(Event)) {
  case event {
    types.TextDelta(_, _, text) ->
      case stream.open {
        OpenText(index) -> #(stream, [text_delta(index, text)])
        _ -> {
          let #(stream, stopped) = close(stream)
          let index = stream.next
          #(
            Stream(..stream, next: index + 1, open: OpenText(index)),
            [
              stopped,
              [start(index, wire.ProxyAnthropicBlockText(""))],
              [text_delta(index, text)],
            ]
              |> list.flatten,
          )
        }
      }
    types.ThinkingDelta(text) ->
      case stream.open {
        OpenThinking(index) -> #(stream, [thinking_delta(index, text)])
        _ -> {
          let #(stream, stopped) = close(stream)
          let index = stream.next
          #(
            Stream(..stream, next: index + 1, open: OpenThinking(index)),
            list.flatten([
              stopped,
              [start(index, wire.ProxyAnthropicBlockThinking("", ""))],
              [thinking_delta(index, text)],
            ]),
          )
        }
      }
    types.CallStarted(output_index, id, name) ->
      case dict.has_key(stream.calls, output_index) {
        True -> #(stream, [])
        False -> {
          let #(stream, stopped) = close(stream)
          let index = stream.next
          let id = sent_id(stream, id)
          #(
            Stream(
              ..stream,
              next: index + 1,
              calls: dict.insert(
                stream.calls,
                output_index,
                Call(index, id, []),
              ),
            ),
            list.append(stopped, [
              start(
                index,
                wire.ProxyAnthropicBlockToolUse(json.object([]), id, name),
              ),
            ]),
          )
        }
      }
    types.ArgumentsDelta(output_index, _, text) ->
      case dict.get(stream.calls, output_index) {
        Ok(Call(index, id, arguments)) if text != "" -> #(
          Stream(
            ..stream,
            calls: dict.insert(
              stream.calls,
              output_index,
              Call(index, id, [text, ..arguments]),
            ),
          ),
          [arguments_delta(index, text)],
        )
        _ -> #(stream, [])
      }
    types.Started(_)
    | types.Responded(_)
    | types.RefusalHeaders(..)
    | types.Metered(..)
    | types.Served(..)
    | types.Billed(_) -> #(stream, [])
  }
}

/// The events that settle a streamed turn: the open block's stop, the rest
/// of each sent call's arguments and its stop, the stop of each sent call the
/// turn did not keep, every call that was never announced whole, then the stop
/// reason and usage. A reply that showed nothing before opens here.
pub fn closing(
  stream: Stream,
  reply: chat.Reply,
  turn: types.Turn,
) -> #(Stream, List(Event)) {
  let metered = option.or(stream.metered, turn.usage)
  let #(stream, opened) = opening(Stream(..stream, metered:), reply)
  let #(stream, stopped) = close(stream)
  let sent =
    list.filter_map(turn.tool_calls, fn(call) {
      list.key_find(turn.call_indices, call.id)
      |> result.try(dict.get(stream.calls, _))
      |> result.map(fn(sent) { #(sent, call) })
    })
  let settled =
    list.flat_map(sent, fn(pair) {
      let #(sent, call) = pair
      let streamed = string.concat(list.reverse(sent.arguments))
      case chat.unsent(sent.id, streamed, call) {
        Some(rest) -> [arguments_delta(sent.index, rest), stop(sent.index)]
        None -> [stop(sent.index)]
      }
    })
  let kept = list.map(sent, fn(pair) { { pair.0 }.index })
  let cut =
    dict.values(stream.calls)
    |> list.map(fn(call) { call.index })
    |> list.filter(fn(index) { !list.contains(kept, index) })
    |> list.sort(int.compare)
    |> list.map(stop)
  let announced = list.map(sent, fn(pair) { { pair.1 }.id })
  let #(stream, whole) =
    turn.tool_calls
    |> list.filter(fn(call) { !list.contains(announced, call.id) })
    |> list.map_fold(stream, fn(stream, call) {
      let index = stream.next
      let id = sent_id(stream, call.id)
      #(
        Stream(
          ..stream,
          next: index + 1,
          calls: dict.insert(stream.calls, -1 - index, Call(index, id, [])),
        ),
        [
          start(
            index,
            wire.ProxyAnthropicBlockToolUse(json.object([]), id, call.name),
          ),
          arguments_delta(index, call.arguments),
          stop(index),
        ],
      )
    })
  #(
    stream,
    list.flatten([
      opened,
      stopped,
      settled,
      cut,
      list.flatten(whole),
      [
        wire.ProxyMessageEventMessageDelta(wire.ProxyMessageDelta(
          delta: wire.ProxyMessageDeltaDelta(
            stop_reason: stop_reason(turn.finish),
            stop_details: stop_details(turn.finish),
          ),
          usage: usage(turn.usage),
        )),
        wire.ProxyMessageEventMessageStop(wire.ProxyMessageStop),
      ],
    ]),
  )
}

/// The events that end a stream whose upstream failed.
pub fn failed(
  stream: Stream,
  reply: chat.Reply,
  message: String,
) -> List(Event) {
  list.append(opening(stream, reply).1, [
    wire.ProxyMessageEventError(message_error(502, message)),
  ])
}

/// The first call to go out carries the reply's token.
fn sent_id(stream: Stream, id: String) -> String {
  case dict.size(stream.calls) {
    0 -> chat.carried_id(id, stream.token)
    _ -> id
  }
}

/// Stops the open text or thinking block.
fn close(stream: Stream) -> #(Stream, List(Event)) {
  case stream.open {
    Closed -> #(stream, [])
    OpenText(index) | OpenThinking(index) -> #(Stream(..stream, open: Closed), [
      stop(index),
    ])
  }
}

fn start(index: Int, block: wire.ProxyAnthropicBlock) -> Event {
  wire.ProxyMessageEventContentBlockStart(wire.ProxyContentBlockStart(
    index,
    block,
  ))
}

fn stop(index: Int) -> Event {
  wire.ProxyMessageEventContentBlockStop(wire.ProxyContentBlockStop(index))
}

fn block_delta(index: Int, delta: wire.ProxyContentBlockDeltaDelta) -> Event {
  wire.ProxyMessageEventContentBlockDelta(wire.ProxyContentBlockDelta(
    index,
    delta,
  ))
}

fn text_delta(index: Int, text: String) -> Event {
  block_delta(index, wire.ProxyContentBlockDeltaDeltaTextDelta(text))
}

fn thinking_delta(index: Int, text: String) -> Event {
  block_delta(index, wire.ProxyContentBlockDeltaDeltaThinkingDelta(text))
}

fn arguments_delta(index: Int, text: String) -> Event {
  block_delta(index, wire.ProxyContentBlockDeltaDeltaInputJsonDelta(text))
}
