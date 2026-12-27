//// Agent Client Protocol v1 as albedo's client uses it: the params it sends,
//// and typed readings of what an agent answers and reports. Fields an agent
//// may omit read as absent instead of failing the message. The shapes are
//// `acp_client.openapi.yaml`'s, whose codecs `generate.sh` writes; this
//// module fills what an agent left out and keeps what the client decides.

import albedo/agent/acp_client/generated/wire/acp
import albedo_json
import albedo_model as types
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub const protocol_version = 1

pub const initialize_method = "initialize"

pub const authenticate_method = "authenticate"

pub const new_session_method = "session/new"

pub const resume_method = "session/resume"

pub const prompt_method = "session/prompt"

/// `omp`'s method that adds a prompt's blocks to the turn it is working on.
/// It takes `prompt`'s params and answers an `outcome`.
pub const steering_method = "_session/steering"

/// Whether a `steering_method` result says the words joined a running turn,
/// which its outcome `injected` does. `promptRequired` says none was running.
pub fn joined() -> Decoder(Bool) {
  use steered <- decode.map(acp.steering_result_decoder())
  steered.outcome == Some("injected")
}

pub const cancel_method = "session/cancel"

pub const close_method = "session/close"

pub const set_option_method = "session/set_config_option"

pub const update_method = "session/update"

pub const permission_method = "session/request_permission"

/// The error code of a request an agent refuses until someone has signed in
/// to it (`auth_required`).
pub const auth_required = -32_000

/// What an agent said about itself answering `initialize`.
pub type Agent {
  Agent(
    protocol: Int,
    name: String,
    version: String,
    /// Whether `session/new` takes an HTTP MCP server.
    http_mcp: Bool,
    /// Whether `session/new` takes `_meta.antigravity.systemPrompt.append`.
    appends_system_prompt: Bool,
    resumes: Bool,
    /// Whether the agent takes `session/close`.
    closes: Bool,
    forks: Bool,
    /// Whether a prompt may carry images.
    pictures: Bool,
    /// Whether a prompt may carry audio.
    audio: Bool,
    /// Whether a prompt may carry a file's bytes as an embedded resource.
    embedded: Bool,
    /// The ids of the ways to sign in that `authenticate` takes, in the
    /// agent's order.
    auth_methods: List(String),
    /// Whether the agent takes words into the turn it is working on through
    /// `steering_method`, as `omp` does, which cancels that turn when it is
    /// sent a second prompt instead.
    steers: Bool,
  )
}

/// `initialize` params. The client serves no file or terminal requests, so
/// the agent keeps its own readers and editors.
pub fn initialize(client_version: String) -> Json {
  acp.encode_initialize_params(acp.InitializeParams(
    protocol_version:,
    client_capabilities: acp.ClientCapabilities(
      fs: acp.FileCapabilities(read_text_file: False, write_text_file: False),
      terminal: False,
    ),
    client_info: acp.ClientInfo(version: client_version),
  ))
}

pub fn agent() -> Decoder(Agent) {
  use said <- decode.map(acp.initialize_result_decoder())
  let capable = said.agent_capabilities
  let sessions = option.then(capable, fn(found) { found.session_capabilities })
  let prompts = option.then(capable, fn(found) { found.prompt_capabilities })
  Agent(
    protocol: said.protocol_version,
    name: said.agent_info
      |> option.then(fn(info) { info.name })
      |> option.unwrap(""),
    version: said.agent_info
      |> option.then(fn(info) { info.version })
      |> option.unwrap(""),
    http_mcp: capable
      |> option.then(fn(found) { found.mcp_capabilities })
      |> option.then(fn(mcp) { mcp.http })
      |> declared,
    appends_system_prompt: capable
      |> option.then(fn(found) { found.meta })
      |> option.then(fn(meta) { meta.antigravity })
      |> option.then(fn(antigravity) { antigravity.system_prompt })
      |> option.then(fn(prompt) { prompt.append })
      |> declared,
    resumes: sessions |> option.then(fn(found) { found.resume }) |> declared,
    closes: sessions |> option.then(fn(found) { found.close }) |> declared,
    forks: sessions |> option.then(fn(found) { found.fork }) |> declared,
    pictures: prompts |> option.then(fn(found) { found.image }) |> declared,
    audio: prompts |> option.then(fn(found) { found.audio }) |> declared,
    embedded: prompts
      |> option.then(fn(found) { found.embedded_context })
      |> declared,
    auth_methods: said.auth_methods
      |> option.unwrap([])
      |> list.map(fn(method) { method.id }),
    steers: said.meta
      |> option.then(fn(meta) { meta.steering })
      |> option.then(fn(steering) { steering.supported })
      |> option.then(boolean)
      |> option.unwrap(False),
  )
}

/// Whether a capability is there: anything an agent puts under its name says
/// it is, but `false`.
fn declared(capability: Option(Dynamic)) -> Bool {
  case capability {
    None -> False
    Some(value) -> option.unwrap(boolean(value), True)
  }
}

fn boolean(value: Dynamic) -> Option(Bool) {
  decode.run(value, decode.bool) |> option.from_result
}

/// `authenticate` params: the agent signs the person in by `method`, one of
/// its `auth_methods`, and answers once they have finished.
pub fn authenticate(method: String) -> Json {
  acp.encode_authenticate_params(acp.AuthenticateParams(method_id: method))
}

/// An MCP server a new session is given.
pub type McpServer {
  HttpMcp(name: String, url: String, headers: List(#(String, String)))
}

/// `session/new` params. `append` is system prompt text for an agent whose
/// `appends_system_prompt` is true; pass None to any other.
pub fn new_session(
  cwd: String,
  servers: List(McpServer),
  append: Option(String),
) -> Json {
  session_params(None, cwd, servers, append)
}

/// `session/resume` params: `new_session`'s, for the conversation `session`
/// that the agent kept from an earlier run. It answers `options`.
pub fn resume_session(
  session: String,
  cwd: String,
  servers: List(McpServer),
  append: Option(String),
) -> Json {
  session_params(Some(session), cwd, servers, append)
}

fn session_params(
  session: Option(String),
  cwd: String,
  servers: List(McpServer),
  append: Option(String),
) -> Json {
  let meta =
    option.map(append, fn(text) {
      acp.SessionMeta(acp.AntigravityMeta(acp.SystemPromptAppend(text)))
    })
  acp.encode_session_params(acp.SessionParams(
    session_id: session,
    cwd:,
    mcp_servers: list.map(servers, mcp_server),
    meta:,
  ))
}

fn mcp_server(server: McpServer) -> acp.McpServerParams {
  let HttpMcp(name, url, headers) = server
  acp.McpServerParams(
    name:,
    url:,
    headers: list.map(headers, fn(header) { acp.HttpHeader(header.0, header.1) }),
  )
}

pub type Choice {
  Choice(value: String, name: String)
}

/// A setting the agent offers for a session, such as its model.
pub type ConfigOption {
  ConfigOption(
    id: String,
    name: String,
    category: String,
    current: String,
    choices: List(Choice),
  )
}

pub type Opened {
  Opened(session: String, options: List(ConfigOption))
}

pub fn opened() -> Decoder(Opened) {
  use result <- decode.map(acp.opened_result_decoder())
  Opened(result.session_id, offered(result.config_options))
}

/// The `configOptions` of a `session/new` or `session/set_config_option`
/// result, or of a `config_option_update`; empty when the agent sent none.
pub fn options() -> Decoder(List(ConfigOption)) {
  use result <- decode.map(acp.options_result_decoder())
  offered(result.config_options)
}

fn offered(options: Option(List(acp.ConfigOption))) -> List(ConfigOption) {
  use option <- list.map(option.unwrap(options, []))
  let choices =
    list.map(option.unwrap(option.options, []), fn(choice) {
      Choice(choice.value, option.unwrap(choice.name, choice.value))
    })
  ConfigOption(
    option.id,
    option.unwrap(option.name, option.id),
    option.unwrap(option.category, ""),
    option.unwrap(option.current_value, ""),
    choices,
  )
}

/// One block of a prompt. `data` is base64 text, already read: an agent
/// takes a message as one line, so a payload cannot be read while it is
/// written, as a provider's request body reads one.
pub type Block {
  Text(String)
  Image(mime_type: String, data: String)
  Audio(mime_type: String, data: String)
  /// A file's bytes, for a type the protocol has no block of its own for,
  /// such as video. `name` is the last segment of the URI it is given.
  Embedded(name: String, mime_type: String, data: String)
}

pub fn prompt(session: String, blocks: List(Block)) -> Json {
  acp.encode_prompt_params(acp.PromptParams(
    session_id: session,
    prompt: list.map(blocks, block),
  ))
}

fn block(block: Block) -> acp.PromptBlock {
  case block {
    Text(text) -> acp.PromptBlockText(acp.TextBlock(text))
    Image(mime_type, data) ->
      acp.PromptBlockImage(acp.ImageBlock(mime_type:, data:))
    Audio(mime_type, data) ->
      acp.PromptBlockAudio(acp.AudioBlock(mime_type:, data:))
    Embedded(name, mime_type, data) ->
      acp.PromptBlockResource(
        acp.ResourceBlock(acp.BlobResource(
          uri: "file:///" <> name,
          mime_type:,
          blob: data,
        )),
      )
  }
}

pub type StopReason {
  EndTurn
  MaxTokens
  MaxTurnRequests
  Refusal
  Cancelled
  OtherStop(String)
}

/// Tokens of one prompt's requests, as the agent counted them.
pub type Usage {
  Usage(
    input: Option(Int),
    output: Option(Int),
    cached_read: Option(Int),
    cached_write: Option(Int),
    thought: Option(Int),
  )
}

/// `used` as a provider reports usage: its input counts what was read from
/// and written to the cache. Keep the ledger's zero defaults here, not in
/// the decoder: metrics distinguish omitted counts from explicit zeros.
pub fn reported(used: Usage) -> types.Usage {
  let read = option.unwrap(used.cached_read, 0)
  let write = option.unwrap(used.cached_write, 0)
  types.Usage(
    input_tokens: option.unwrap(used.input, 0) + read + write,
    output_tokens: option.unwrap(used.output, 0),
    cached_input_tokens: Some(read),
    cache_creation_tokens: Some(write),
    cache_write_5m_tokens: None,
    cache_write_1h_tokens: None,
    reasoning_tokens: Some(option.unwrap(used.thought, 0)),
  )
}

pub type Stopped {
  Stopped(reason: StopReason, usage: Option(Usage))
}

pub fn stopped() -> Decoder(Stopped) {
  use result <- decode.map(acp.prompt_result_decoder())
  let reason = case result.stop_reason {
    "end_turn" -> EndTurn
    "max_tokens" -> MaxTokens
    "max_turn_requests" -> MaxTurnRequests
    "refusal" -> Refusal
    "cancelled" -> Cancelled
    other -> OtherStop(other)
  }
  let usage = {
    use used <- option.map(option.flatten(result.usage))
    Usage(
      input: used.input_tokens,
      output: used.output_tokens,
      cached_read: used.cached_read_tokens,
      cached_write: used.cached_write_tokens,
      thought: used.thought_tokens,
    )
  }
  Stopped(reason, usage)
}

/// The failure an agent reported as its whole reply. agy answers `end_turn`
/// with a line such as "⚠ failed to construct executor: ..." when it cannot
/// run the turn at all, so that text is an error, not an answer.
pub fn executor_error(reply: String) -> Option(String) {
  let line = case string.trim(reply) {
    "⚠\u{fe0f}" <> rest -> string.trim(rest)
    "⚠" <> rest -> string.trim(rest)
    other -> other
  }
  let whole = !string.contains(line, "\n") && line != string.trim(reply)
  let named =
    string.starts_with(line, "agent executor error:")
    || string.starts_with(line, "failed to construct executor:")
  case whole && named {
    True -> Some(line)
    False -> None
  }
}

/// `session/close` params: the agent stops what `session` is doing and
/// frees what it holds open for it.
pub fn close_session(session: String) -> Json {
  acp.encode_session_ref(acp.SessionRef(session_id: session))
}

/// `session/cancel` notification params.
pub fn cancel(session: String) -> Json {
  close_session(session)
}

pub fn set_option(session: String, option: String, value: String) -> Json {
  acp.encode_set_option_params(acp.SetOptionParams(
    session_id: session,
    config_id: option,
    value:,
  ))
}

pub type ToolStatus {
  Pending
  InProgress
  Completed
  Failed
}

/// A tool call as one update describes it. Only `id` is always present: a
/// later update repeats or adds fields. `input` and `output` are JSON text,
/// except an output the agent sent as a string, which is that string.
pub type ToolCall {
  ToolCall(
    id: String,
    name: Option(String),
    title: Option(String),
    kind: Option(String),
    status: Option(ToolStatus),
    input: Option(String),
    output: Option(String),
    /// The text blocks of its content.
    text: List(String),
  )
}

/// Whether `label`, an agent's name or title for one of its tool calls, is
/// the tool `tool` of the MCP server `server` and nothing more. Agents spell
/// that their own way: `mcp__albedo_python` (`omp`), `mcp_albedo.python`,
/// `python (albedo MCP Server)`. A shell command that runs such a tool with
/// arguments names more than the tool.
pub fn names_tool(label: String, server: String, tool: String) -> Bool {
  let words =
    string.lowercase(label)
    |> string.to_graphemes
    |> list.map(fn(grapheme) {
      case string.contains("abcdefghijklmnopqrstuvwxyz0123456789", grapheme) {
        True -> grapheme
        False -> " "
      }
    })
    |> string.concat
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
  list.contains(words, string.lowercase(server))
  && list.contains(words, tool)
  && list.all(words, fn(word) {
    list.contains(
      [string.lowercase(server), tool, "mcp", "server", "tool"],
      word,
    )
  })
}

pub type Update {
  MessageChunk(text: String)
  ThoughtChunk(text: String)
  ToolCalled(ToolCall)
  ToolChanged(ToolCall)
  /// Tokens the conversation holds, and the window it fills.
  ContextUsed(used: Int, size: Int)
  OptionsChanged(List(ConfigOption))
  Titled(String)
  /// An update this client does not read, by its `sessionUpdate` name.
  Unread(kind: String)
}

/// The session and update of `session/update` params.
pub fn update() -> Decoder(#(String, Update)) {
  use session <- decode.field("sessionId", decode.string)
  use update <- decode.field("update", {
    use kind <- decode.field("sessionUpdate", decode.string)
    case kind {
      "agent_message_chunk" -> chunk(kind, MessageChunk)
      "agent_thought_chunk" -> chunk(kind, ThoughtChunk)
      "tool_call" -> tool_call() |> decode.map(ToolCalled)
      "tool_call_update" -> tool_call() |> decode.map(ToolChanged)
      "usage_update" -> {
        use context <- decode.map(acp.context_usage_decoder())
        ContextUsed(
          option.unwrap(context.used, 0),
          option.unwrap(context.size, 0),
        )
      }
      "config_option_update" -> options() |> decode.map(OptionsChanged)
      "session_info_update" -> {
        use info <- decode.map(acp.session_info_decoder())
        Titled(option.unwrap(info.title, ""))
      }
      other -> decode.success(Unread(other))
    }
  })
  decode.success(#(session, update))
}

/// A chunk's text as `as_update`, or the kind of a chunk that carries
/// something else.
fn chunk(kind: String, as_update: fn(String) -> Update) -> Decoder(Update) {
  use chunk <- decode.map(acp.content_chunk_decoder())
  case chunk_text(chunk) {
    Ok(text) -> as_update(text)
    Error(Nil) -> Unread(kind)
  }
}

fn chunk_text(chunk: acp.ContentChunk) -> Result(String, Nil) {
  chunk.content
  |> option.then(fn(content) { content.text })
  |> option.to_result(Nil)
}

fn tool_call() -> Decoder(ToolCall) {
  acp.tool_call_fields_decoder() |> decode.map(called)
}

fn called(call: acp.ToolCallFields) -> ToolCall {
  let status =
    call.status
    |> option.flatten
    |> option.then(fn(status) {
      case status {
        "pending" -> Some(Pending)
        "in_progress" -> Some(InProgress)
        "completed" -> Some(Completed)
        "failed" -> Some(Failed)
        _ -> None
      }
    })
  ToolCall(
    id: call.tool_call_id,
    name: option.flatten(call.name),
    title: option.flatten(call.title),
    kind: option.flatten(call.kind),
    status:,
    input: option.then(call.raw_input, json_text),
    output: option.then(call.raw_output, json_text),
    text: list.filter_map(option.unwrap(call.content, []), chunk_text),
  )
}

/// A JSON value as text: a string as it is, anything else re-encoded, and
/// null as absent.
fn json_text(value: Dynamic) -> Option(String) {
  case decode.run(value, decode.string) {
    Ok(text) -> Some(text)
    Error(_) ->
      decode.run(value, decode.optional(decode.dynamic))
      |> result.unwrap(None)
      |> option.map(albedo_json.encode)
  }
}

pub type PermissionOption {
  PermissionOption(id: String, name: String, kind: String)
}

/// The agent asking whether a tool call may run.
pub type Permission {
  Permission(session: String, call: ToolCall, options: List(PermissionOption))
}

/// `session/request_permission` params.
pub fn permission() -> Decoder(Permission) {
  use asked <- decode.map(acp.permission_request_decoder())
  let options =
    list.map(option.unwrap(asked.options, []), fn(choice) {
      PermissionOption(
        choice.option_id,
        option.unwrap(choice.name, choice.option_id),
        option.unwrap(choice.kind, ""),
      )
    })
  Permission(asked.session_id, called(asked.tool_call), options)
}

/// The answer that picks one of a permission request's options.
pub fn selected(option: String) -> Json {
  answer("selected", Some(option))
}

/// The answer to a permission request whose turn was cancelled.
pub fn cancelled() -> Json {
  answer("cancelled", None)
}

fn answer(outcome: String, option: Option(String)) -> Json {
  acp.encode_permission_answer(
    acp.PermissionAnswer(acp.PermissionOutcome(outcome:, option_id: option)),
  )
}
