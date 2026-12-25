//// Agent Client Protocol v1 as albedo's client uses it: the params it sends,
//// and typed readings of what an agent answers and reports. Fields an agent
//// may omit read as absent instead of failing the message.

import albedo_json
import albedo_model as types
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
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
  use outcome <- decode.optional_field("outcome", "", decode.string)
  decode.success(outcome == "injected")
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
  json.object([
    #("protocolVersion", json.int(protocol_version)),
    #(
      "clientCapabilities",
      json.object([
        #(
          "fs",
          json.object([
            #("readTextFile", json.bool(False)),
            #("writeTextFile", json.bool(False)),
          ]),
        ),
        #("terminal", json.bool(False)),
      ]),
    ),
    #(
      "clientInfo",
      json.object([
        #("name", json.string("albedo")),
        #("title", json.string("Albedo")),
        #("version", json.string(client_version)),
      ]),
    ),
  ])
}

pub fn agent() -> Decoder(Agent) {
  let capability = fn(path) {
    decode.optionally_at(
      ["agentCapabilities", ..path],
      False,
      decode.one_of(decode.bool, [decode.success(True)]),
    )
  }
  use protocol <- decode.field("protocolVersion", decode.int)
  use name <- decode.then(decode.optionally_at(
    ["agentInfo", "name"],
    "",
    decode.string,
  ))
  use version <- decode.then(decode.optionally_at(
    ["agentInfo", "version"],
    "",
    decode.string,
  ))
  use http_mcp <- decode.then(capability(["mcpCapabilities", "http"]))
  use appends_system_prompt <- decode.then(
    capability(["_meta", "antigravity", "systemPrompt", "append"]),
  )
  use resumes <- decode.then(capability(["sessionCapabilities", "resume"]))
  use closes <- decode.then(capability(["sessionCapabilities", "close"]))
  use forks <- decode.then(capability(["sessionCapabilities", "fork"]))
  use pictures <- decode.then(capability(["promptCapabilities", "image"]))
  use audio <- decode.then(capability(["promptCapabilities", "audio"]))
  use embedded <- decode.then(
    capability(["promptCapabilities", "embeddedContext"]),
  )
  use auth_methods <- decode.optional_field(
    "authMethods",
    [],
    decode.list(decode.at(["id"], decode.string)),
  )
  use steers <- decode.then(decode.optionally_at(
    ["_meta", "steering", "supported"],
    False,
    decode.one_of(decode.bool, [decode.success(False)]),
  ))
  decode.success(Agent(
    protocol:,
    name:,
    version:,
    http_mcp:,
    appends_system_prompt:,
    resumes:,
    closes:,
    forks:,
    pictures:,
    audio:,
    embedded:,
    auth_methods:,
    steers:,
  ))
}

/// `authenticate` params: the agent signs the person in by `method`, one of
/// its `auth_methods`, and answers once they have finished.
pub fn authenticate(method: String) -> Json {
  json.object([#("methodId", json.string(method))])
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
  json.object(session_fields(cwd, servers, append))
}

/// `session/resume` params: `new_session`'s, for the conversation `session`
/// that the agent kept from an earlier run. It answers `options`.
pub fn resume_session(
  session: String,
  cwd: String,
  servers: List(McpServer),
  append: Option(String),
) -> Json {
  json.object([
    #("sessionId", json.string(session)),
    ..session_fields(cwd, servers, append)
  ])
}

fn session_fields(
  cwd: String,
  servers: List(McpServer),
  append: Option(String),
) -> List(#(String, Json)) {
  let meta = case append {
    None -> []
    Some(text) -> [
      #(
        "_meta",
        json.object([
          #(
            "antigravity",
            json.object([
              #("systemPrompt", json.object([#("append", json.string(text))])),
            ]),
          ),
        ]),
      ),
    ]
  }
  [
    #("cwd", json.string(cwd)),
    #("mcpServers", json.array(servers, mcp_server)),
    ..meta
  ]
}

fn mcp_server(server: McpServer) -> Json {
  let HttpMcp(name, url, headers) = server
  json.object([
    #("type", json.string("http")),
    #("name", json.string(name)),
    #("url", json.string(url)),
    #(
      "headers",
      json.array(headers, fn(header) {
        json.object([
          #("name", json.string(header.0)),
          #("value", json.string(header.1)),
        ])
      }),
    ),
  ])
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
  use session <- decode.field("sessionId", decode.string)
  use options <- decode.then(options())
  decode.success(Opened(session, options))
}

/// The `configOptions` of a `session/new` or `session/set_config_option`
/// result, or of a `config_option_update`; empty when the agent sent none.
pub fn options() -> Decoder(List(ConfigOption)) {
  decode.optionally_at(["configOptions"], [], decode.list(config_option()))
}

fn config_option() -> Decoder(ConfigOption) {
  use id <- decode.field("id", decode.string)
  use name <- decode.optional_field("name", id, decode.string)
  use category <- decode.optional_field("category", "", decode.string)
  use current <- decode.optional_field("currentValue", "", decode.string)
  use choices <- decode.optional_field("options", [], decode.list(choice()))
  decode.success(ConfigOption(id, name, category, current, choices))
}

fn choice() -> Decoder(Choice) {
  use value <- decode.field("value", decode.string)
  use name <- decode.optional_field("name", value, decode.string)
  decode.success(Choice(value, name))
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
  json.object([
    #("sessionId", json.string(session)),
    #("prompt", json.array(blocks, block)),
  ])
}

fn block(block: Block) -> Json {
  case block {
    Text(text) ->
      json.object([#("type", json.string("text")), #("text", json.string(text))])
    Image(mime_type, data) -> media("image", mime_type, data)
    Audio(mime_type, data) -> media("audio", mime_type, data)
    Embedded(name, mime_type, data) ->
      json.object([
        #("type", json.string("resource")),
        #(
          "resource",
          json.object([
            #("uri", json.string("file:///" <> name)),
            #("mimeType", json.string(mime_type)),
            #("blob", json.string(data)),
          ]),
        ),
      ])
  }
}

fn media(kind: String, mime_type: String, data: String) -> Json {
  json.object([
    #("type", json.string(kind)),
    #("mimeType", json.string(mime_type)),
    #("data", json.string(data)),
  ])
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
    input: Int,
    output: Int,
    cached_read: Int,
    cached_write: Int,
    thought: Int,
  )
}

/// `used` as a provider reports usage: its input counts what was read from
/// and written to the cache.
pub fn reported(used: Usage) -> types.Usage {
  types.Usage(
    input_tokens: used.input + used.cached_read + used.cached_write,
    output_tokens: used.output,
    cached_input_tokens: Some(used.cached_read),
    cache_creation_tokens: Some(used.cached_write),
    cache_write_5m_tokens: None,
    cache_write_1h_tokens: None,
    reasoning_tokens: Some(used.thought),
  )
}

pub type Stopped {
  Stopped(reason: StopReason, usage: Option(Usage))
}

pub fn stopped() -> Decoder(Stopped) {
  use name <- decode.field("stopReason", decode.string)
  use usage <- decode.optional_field("usage", None, decode.optional(usage()))
  decode.success(Stopped(
    case name {
      "end_turn" -> EndTurn
      "max_tokens" -> MaxTokens
      "max_turn_requests" -> MaxTurnRequests
      "refusal" -> Refusal
      "cancelled" -> Cancelled
      other -> OtherStop(other)
    },
    usage,
  ))
}

fn usage() -> Decoder(Usage) {
  let count = fn(name, next) {
    decode.optional_field(name, 0, decode.int, next)
  }
  use input <- count("inputTokens")
  use output <- count("outputTokens")
  use cached_read <- count("cachedReadTokens")
  use cached_write <- count("cachedWriteTokens")
  use thought <- count("thoughtTokens")
  decode.success(Usage(input, output, cached_read, cached_write, thought))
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
  json.object([#("sessionId", json.string(session))])
}

/// `session/cancel` notification params.
pub fn cancel(session: String) -> Json {
  json.object([#("sessionId", json.string(session))])
}

pub fn set_option(session: String, option: String, value: String) -> Json {
  json.object([
    #("sessionId", json.string(session)),
    #("configId", json.string(option)),
    #("value", json.string(value)),
  ])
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
      "agent_message_chunk" -> chunk(kind) |> decode.map(read(_, MessageChunk))
      "agent_thought_chunk" -> chunk(kind) |> decode.map(read(_, ThoughtChunk))
      "tool_call" -> tool_call() |> decode.map(ToolCalled)
      "tool_call_update" -> tool_call() |> decode.map(ToolChanged)
      "usage_update" -> {
        use used <- decode.optional_field("used", 0, decode.int)
        use size <- decode.optional_field("size", 0, decode.int)
        decode.success(ContextUsed(used, size))
      }
      "config_option_update" -> options() |> decode.map(OptionsChanged)
      "session_info_update" -> {
        use title <- decode.optional_field("title", "", decode.string)
        decode.success(Titled(title))
      }
      other -> decode.success(Unread(other))
    }
  })
  decode.success(#(session, update))
}

/// A chunk's text, or the kind of a chunk that carries something else.
fn chunk(kind: String) -> Decoder(Result(String, String)) {
  decode.optionally_at(
    ["content", "text"],
    Error(kind),
    decode.string |> decode.map(Ok),
  )
}

fn read(
  chunk: Result(String, String),
  as_update: fn(String) -> Update,
) -> Update {
  case chunk {
    Ok(text) -> as_update(text)
    Error(kind) -> Unread(kind)
  }
}

fn tool_call() -> Decoder(ToolCall) {
  let text = fn(name, next) {
    decode.optional_field(name, None, decode.optional(decode.string), next)
  }
  use id <- decode.field("toolCallId", decode.string)
  use name <- text("name")
  use title <- text("title")
  use kind <- text("kind")
  use status <- text("status")
  use input <- decode.optional_field("rawInput", None, json_text())
  use output <- decode.optional_field("rawOutput", None, json_text())
  use content <- decode.optional_field(
    "content",
    [],
    decode.list(decode.optionally_at(
      ["content", "text"],
      None,
      decode.string |> decode.map(Some),
    )),
  )
  decode.success(ToolCall(
    id:,
    name:,
    title:,
    kind:,
    status: option.then(status, fn(status) {
      case status {
        "pending" -> Some(Pending)
        "in_progress" -> Some(InProgress)
        "completed" -> Some(Completed)
        "failed" -> Some(Failed)
        _ -> None
      }
    }),
    input:,
    output:,
    text: option.values(content),
  ))
}

/// A JSON value as text: a string as it is, anything else re-encoded, and
/// null as absent.
fn json_text() -> Decoder(Option(String)) {
  decode.one_of(decode.string |> decode.map(Some), [
    decode.optional(decode.dynamic)
    |> decode.map(option.map(_, albedo_json.encode)),
  ])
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
  use session <- decode.field("sessionId", decode.string)
  use call <- decode.field("toolCall", tool_call())
  use options <- decode.optional_field(
    "options",
    [],
    decode.list({
      use id <- decode.field("optionId", decode.string)
      use name <- decode.optional_field("name", id, decode.string)
      use kind <- decode.optional_field("kind", "", decode.string)
      decode.success(PermissionOption(id, name, kind))
    }),
  )
  decode.success(Permission(session, call, options))
}

/// The answer that picks one of a permission request's options.
pub fn selected(option: String) -> Json {
  json.object([
    #(
      "outcome",
      json.object([
        #("outcome", json.string("selected")),
        #("optionId", json.string(option)),
      ]),
    ),
  ])
}

/// The answer to a permission request whose turn was cancelled.
pub fn cancelled() -> Json {
  json.object([
    #("outcome", json.object([#("outcome", json.string("cancelled"))])),
  ])
}
