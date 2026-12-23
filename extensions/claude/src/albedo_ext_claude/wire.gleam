//// Albedo chat history into Anthropic Messages. Replay preserves Claude's
//// signed thinking blocks; foreign-model turns replay as text and tool calls.

import albedo_anthropic/content
import albedo_anthropic/refusal
import albedo_anthropic/request as messages_request
import albedo_anthropic/schema
import albedo_anthropic/stream as messages_stream
import albedo_anthropic/thread
import albedo_bytes/scalars
import albedo_ext_claude/billing
import albedo_ext_claude/fast as fast_mode
import albedo_http/body as request_body
import albedo_json/decoding
import albedo_model as types
import albedo_model/cost
import albedo_model/replay
import albedo_model/thread as threads
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_sdk/anthropic_files as files
import albedo_sdk/network_context
import albedo_sdk/rotation
import albedo_sdk/token_count
import gleam/bit_array
import gleam/bool
import gleam/crypto.{Sha256}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type Message {
  Message(role: String, blocks: List(content.Block))
}

type History {
  History(messages: List(Message), calls: Dict(String, String))
}

/// Claude alone sends Claude Code tool aliases on the Messages wire.
pub fn reducer(model: String, tools: List(types.Tool)) -> Reducer {
  messages_stream.reducer_with_names(model, tools, cost.none, claude_name)
}

/// Send with Claude's identity encoder and matching tool-name reducer. A
/// refused request may name an uploaded file Anthropic no longer has, so its
/// body goes to the file cache as it is read.
pub fn stream_for_mode(
  home: String,
  auth: Auth,
  request: types.Request,
  fast: Bool,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use mode <- thread.exchange(request.options.thread)
  use #(encoded_mode, exchange) <- result.try(encode_messages(
    home,
    auth,
    request,
    [],
    fast,
    mode,
  ))
  // Claude Code gzips its Messages bodies too.
  let exchange =
    albedo_openai.Exchange(
      ..exchange,
      body: request_body.gzip(exchange.body),
      refusal: fn(status, body) {
        case status >= 400 && status < 500 {
          True -> files.reject(store(home), owner(auth), body)
          False -> Nil
        }
        refusal.http(status, body)
      },
    )
  albedo_openai.exchange_with_recovery(
    exchange,
    network_context.transport(),
    reducer(request.model, request.tools),
    on_event,
    thread.recovery(encoded_mode),
  )
  |> result.map(fn(turn) { #(encoded_mode, turn) })
}

/// The Claude Code release requests claim to be. Anthropic refuses newer models
/// to older clients (`claude_code_version_too_old`), so this tracks the newest
/// published CLI.
const claude_code_version = "2.1.319"

/// How requests authenticate. A subscription token only serves requests that
/// pass as Claude Code; a Console API key is billed per token, so it skips the
/// billing block, metadata and Claude Code headers.
pub type Auth {
  Subscription(access: String, account: String, device: String, session: String)
  ApiKey(key: String)
}

/// The credential header, shared by Messages and the Files API.
fn auth_header(auth: Auth) -> #(String, String) {
  case auth {
    Subscription(access:, ..) -> #("authorization", "Bearer " <> access)
    ApiKey(key) -> #("x-api-key", key)
  }
}

/// Where Claude's uploaded pictures are cached: `claude-files.json`.
pub fn store(home: String) -> files.Store {
  files.Store(home, "claude")
}

/// Anthropic's Files API, as `auth` reaches it.
pub fn files_api(auth: Auth) -> files.Api {
  files.Api("https://api.anthropic.com/v1/files", [auth_header(auth)])
}

/// The non-secret owner of requests and uploaded files: the OAuth account
/// UUID, or a key's hash label.
pub fn owner(auth: Auth) -> String {
  case auth {
    Subscription(account:, ..) -> account
    ApiKey(key) -> rotation.key_label(key)
  }
}

pub fn encode(
  home: String,
  auth: Auth,
  request: types.Request,
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_with(home, auth, request, [])
}

/// `encode`, with `hosted` server tools, such as web search, after the
/// request's own.
pub fn encode_with(
  home: String,
  auth: Auth,
  request: types.Request,
  hosted: List(Json),
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_for_mode(home, auth, request, hosted, False)
}

/// Explicitly request documented Anthropic Fast mode; ordinary encoders retain
/// their prior request bytes and headers by delegating with `fast = False`.
pub fn encode_for_mode(
  home: String,
  auth: Auth,
  request: types.Request,
  hosted: List(Json),
  fast: Bool,
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_messages(home, auth, request, hosted, fast, request.options.thread)
  |> result.map(fn(encoded) { encoded.1 })
}

fn encode_messages(
  home: String,
  auth: Auth,
  request: types.Request,
  hosted: List(Json),
  fast: Bool,
  mode: Option(types.Thread),
) -> Result(#(Option(types.Thread), albedo_openai.Exchange), types.Error) {
  let #(_, secret) = auth_header(auth)
  use <- bool.guard(
    secret == ""
      || string.contains(secret, "\r")
      || string.contains(secret, "\n"),
    Error(types.InvalidRequest("invalid Claude credential")),
  )
  use <- bool.guard(
    fast && { !is_api_key(auth) || fast_mode.for_model(request.model) == None },
    Error(types.InvalidRequest(
      "Claude Fast mode requires a documented exact model id and Console API key",
    )),
  )
  use max_tokens <- result.try(types.required_output_limit(
    request,
    "Anthropic Messages",
  ))
  use messages <- result.try(build_messages(
    files.snapshot(store(home), owner(auth)),
    request,
  ))
  let #(mode, messages) =
    threads.select(mode, messages, fn(message) { message.role == "assistant" })
  let metadata = case auth {
    Subscription(account:, device:, session:, ..) -> [
      #(
        "metadata",
        json.object([
          #(
            "user_id",
            json.string(
              json.to_string(
                json.object([
                  #("device_id", json.string(device)),
                  #("account_uuid", json.string(account)),
                  #("session_id", json.string(session)),
                ]),
              ),
            ),
          ),
        ]),
      ),
    ]
    ApiKey(_) -> []
  }
  // Haiku 4.5 rejects effort under its alias and its dated id alike.
  let effort = case string.starts_with(request.model, "claude-haiku-4-5") {
    True -> None
    False -> request.options.effort
  }
  let #(system, tools) = case mode {
    Some(types.ContinueThread(_)) -> #([], [])
    _ -> #(system_field(auth, request, True), tools_field(request, hosted))
  }
  let fields =
    list.flatten([
      tool_choice_field(request),
      tools,
      thread.fields(mode),
      case fast {
        True -> [#("speed", json.string("fast"))]
        False -> []
      },
      [
        #("model", json.string(request.model)),
        #("messages", json.preprocessed_array(list.map(messages, message_json))),
        #("max_tokens", json.int(max_tokens)),
        #("stream", json.bool(True)),
      ],
      metadata,
      context_management_fields(mode, effort),
      system,
    ])
  let fields = case effort {
    Some(effort) ->
      list.append(messages_request.adaptive_thinking_fields(effort), fields)
    None -> fields
  }
  use <- bool.guard(
    request.model == "",
    Error(types.InvalidRequest("invalid Claude model")),
  )
  Ok(#(
    mode,
    albedo_openai.Exchange(
      "https://api.anthropic.com/v1/messages",
      request_headers(auth, request, effort, fast, mode),
      json.to_string_tree(json.object(fields)),
      120_000,
      None,
      8 * 1024 * 1024,
      True,
      refusal: refusal.http,
    ),
  ))
}

fn context_management_fields(
  thread: Option(types.Thread),
  effort: Option(types.Effort),
) -> List(#(String, Json)) {
  // Threaded requests validate edits even when thinking is not enabled.
  use <- bool.guard(option.is_some(thread) && option.is_none(effort), [])
  [
    #(
      "context_management",
      json.object([
        #(
          "edits",
          json.preprocessed_array([
            json.object([
              #("type", json.string("clear_thinking_20251015")),
              #("keep", json.string("all")),
            ]),
          ]),
        ),
      ]),
    ),
  ]
}

/// The headers of a Messages request, or of the count request for one:
/// the credential, Claude Code's identity for a subscription, and the beta
/// flags the model and the request's effort and speed call for.
fn request_headers(
  auth: Auth,
  request: types.Request,
  effort: Option(types.Effort),
  fast: Bool,
  mode: Option(types.Thread),
) -> List(#(String, String)) {
  let #(identity_betas, identity_headers) = case auth {
    Subscription(session:, ..) -> #(
      ["claude-code-20250219", "oauth-2025-04-20"],
      [
        #(
          "user-agent",
          "claude-cli/" <> claude_code_version <> " (external, cli)",
        ),
        #("x-app", "cli"),
        #("x-stainless-lang", "js"),
        #("x-stainless-runtime", "node"),
        #("x-stainless-package-version", "0.112.1"),
        #("x-stainless-retry-count", "0"),
        #("x-stainless-timeout", "600"),
        #("x-stainless-arch", "arm64"),
        #("x-stainless-os", "MacOS"),
        #("x-stainless-runtime-version", "v26.3.0"),
        #("x-claude-code-session-id", session),
        #("anthropic-dangerous-direct-browser-access", "true"),
      ],
    )
    ApiKey(_) -> #([], [])
  }
  let betas =
    list.flatten([
      identity_betas,
      [
        "interleaved-thinking-2025-05-14", "thinking-token-count-2026-05-13",
        "context-management-2025-06-27", "prompt-caching-scope-2026-01-05",
      ],
      case request.model {
        "claude-haiku-4-5" -> []
        "claude-sonnet-5" -> ["mid-conversation-system-2026-04-07"]
        "claude-opus-5-5" | "claude-fable-5-1" -> [
          "mid-conversation-system-2026-04-07",
          "per-turn-control-2026-07-01",
          "mid-conversation-tool-changes-2026-07-01",
        ]
        _ -> [
          "mid-conversation-system-2026-04-07",
          "mid-conversation-tool-changes-2026-07-01",
        ]
      },
      case effort {
        Some(_) -> ["effort-2025-11-24"]
        None -> []
      },
      case fast && request.model != "claude-opus-5-5" {
        True -> ["fast-mode-2026-02-01"]
        False -> []
      },
      ["extended-cache-ttl-2025-04-11"],
      thread.betas(mode),
    ])
  list.flatten([
    [
      auth_header(auth),
      #("anthropic-version", "2023-06-01"),
      #("anthropic-beta", string.join(betas, ",")),
    ],
    identity_headers,
    [#("content-type", "application/json"), #("accept", "application/json")],
  ])
}

/// Claude Code history, newest first, with uploaded files by reference.
fn build_messages(
  files: files.Snapshot,
  request: types.Request,
) -> Result(List(Message), types.Error) {
  use history <- result.map(
    list.try_fold(
      mark_last(request.input, fn(input, last) {
        #(input, last && request.options.cache && content.marks_tail(input))
      }),
      History([], dict.new()),
      fn(history, pair) { add(history, pair.0, request.model, files, pair.1) },
    ),
  )
  history.messages
}

fn message_json(message: Message) -> Json {
  json.object([
    #("role", json.string(message.role)),
    #(
      "content",
      json.preprocessed_array(list.map(message.blocks, content.to_json)),
    ),
  ])
}

/// The `system` field: Claude Code's identity, and for a subscription its
/// billing block, with the request's own instructions. Empty when none. The
/// billing block of a stream request carries the marker its transport fills
/// with the body's digits; a count, which none attests, carries placeholders.
fn system_field(
  auth: Auth,
  request: types.Request,
  attested: Bool,
) -> List(#(String, Json)) {
  let first_user =
    request.input
    |> list.find_map(fn(input) {
      case input {
        types.User(text) | types.UserImage(text, _) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap("")
  case system_blocks(auth, request, first_user, attested) {
    [] -> []
    blocks -> [#("system", json.preprocessed_array(blocks))]
  }
}

/// The `tools` field: the request's tools in Claude Code's names, then the
/// hosted ones. Empty with neither.
fn tools_field(
  request: types.Request,
  hosted: List(Json),
) -> List(#(String, Json)) {
  case request.tools, hosted {
    [], [] -> []
    tools, _ -> [
      #(
        "tools",
        json.preprocessed_array(list.append(
          mark_last(tools, fn(tool, last) {
            tool_block(tool, last && request.options.cache)
          }),
          hosted,
        )),
      ),
    ]
  }
}

fn tool_choice_field(request: types.Request) -> List(#(String, Json)) {
  case request.options.tool_choice {
    Some(types.NoTool) -> [
      #("tool_choice", json.object([#("type", json.string("none"))])),
    ]
    Some(types.AnyTool) -> [
      #("tool_choice", json.object([#("type", json.string("any"))])),
    ]
    Some(types.NamedTool(name)) -> [
      #(
        "tool_choice",
        json.object([
          #("type", json.string("tool")),
          #("name", json.string(claude_name(name))),
        ]),
      ),
    ]
    _ -> []
  }
}

/// Claude counts a request at `/v1/messages/count_tokens`, with the headers
/// of a Messages request: what Claude Code sends to count a prompt. The
/// endpoint is documented for API keys; a subscription token may be refused
/// it, so any refusal of a subscription's count marks it absent.
pub fn count_endpoint(
  auth: Auth,
  request: types.Request,
) -> token_count.Endpoint {
  token_count.Endpoint(
    "https://api.anthropic.com/v1/messages/count_tokens",
    request_headers(auth, request, None, False, None),
    ["input_tokens"],
    refusal.http,
    case auth {
      Subscription(..) -> token_count.AnyRefusal
      ApiKey(_) -> token_count.NotFound
    },
  )
}

/// The request as the count endpoint takes it: the model, the messages in
/// Claude's identity encoding, and the system, tools and tool choice. It has
/// no output limit, streaming, speed, metadata or context management, which
/// that endpoint refuses. The endpoint takes no uploaded file either, so a
/// request whose images go by file reference is not counted: `Unsupported`,
/// before any call.
pub fn count_body(
  home: String,
  auth: Auth,
  request: types.Request,
) -> Result(Json, types.Error) {
  use <- bool.guard(
    request.model == "",
    Error(types.InvalidRequest("invalid Claude model")),
  )
  let files = files.snapshot(store(home), owner(auth))
  use <- bool.guard(
    list.any(request_images(request.input), fn(image) {
      result.is_ok(files.source(files, types.image_data(image)))
    }),
    Error(types.Unsupported(
      "Anthropic's count endpoint takes no uploaded files",
    )),
  )
  use messages <- result.map(build_messages(files, request))
  let messages = list.reverse(messages) |> list.map(message_json)
  json.object(
    list.flatten([
      [
        #("model", json.string(request.model)),
        #("messages", json.preprocessed_array(messages)),
      ],
      system_field(auth, request, False),
      tools_field(request, []),
      tool_choice_field(request),
    ]),
  )
}

fn is_api_key(auth: Auth) -> Bool {
  case auth {
    ApiKey(_) -> True
    Subscription(..) -> False
  }
}

fn add(
  history: History,
  input: types.Input,
  model: String,
  files: files.Snapshot,
  last: Bool,
) -> Result(History, types.Error) {
  use #(history, role, blocks) <- result.map(input_blocks(
    history,
    input,
    model,
    files,
  ))
  let mark = case last {
    True -> Some(tail_cache())
    False -> None
  }
  push(history, role, content.mark(blocks, mark))
}

/// The role and blocks `input` is sent as, with the calls a replayed turn
/// adds for the tool results after it.
fn input_blocks(
  history: History,
  input: types.Input,
  model: String,
  files: files.Snapshot,
) -> Result(#(History, String, List(content.Block)), types.Error) {
  let images = list.map(_, image_block(files, _))
  case input {
    types.User(text) -> Ok(#(history, "user", content.text(text)))
    types.Assistant(text) -> Ok(#(history, "assistant", content.text(text)))
    // An empty text carries no block: compaction frames follow the archive
    // prompt as bare images in one user message.
    types.UserImage(text, attached) ->
      Ok(#(history, "user", list.append(content.text(text), images(attached))))
    types.ToolOutput(id, text, attached) -> {
      use _ <- result.map(
        dict.get(history.calls, id)
        |> result.replace_error(types.InvalidRequest(
          "tool output without preceding Claude tool call: " <> id,
        )),
      )
      #(history, "user", [
        case attached {
          [] -> content.text_result(id, text)
          _ ->
            content.tool_result(
              id,
              list.append(content.text(text), images(attached)),
            )
        },
      ])
    }
    types.Replay(item) -> {
      use message <- result.map(
        types.inspect_item(item, replay_decoder())
        |> result.map_error(fn(error) {
          types.InvalidRequest(
            "invalid assistant replay message: "
            <> decoding.decode_errors(error),
          )
        }),
      )
      let blocks = case
        messages_request.native_blocks(
          message.details,
          model,
          message.text,
          message.calls,
          claude_name,
        )
      {
        Some(blocks) -> blocks
        None -> portable_blocks(message)
      }
      let calls =
        list.fold(message.calls, history.calls, fn(calls, call) {
          dict.insert(calls, call.id, call.name)
        })
      #(History(..history, calls: calls), "assistant", blocks)
    }
  }
}

type Replay {
  Replay(
    text: String,
    thinking: String,
    calls: List(types.ToolCall),
    details: List(#(String, List(Dynamic))),
  )
}

fn replay_decoder() -> decode.Decoder(Replay) {
  use message <- decode.then(
    replay.message_decoder(messages_request.native_detail(
      messages_stream.blocks_detail,
    )),
  )
  use thinking <- decode.optional_field("reasoning_content", "", decode.string)
  decode.success(Replay(message.text, thinking, message.calls, message.details))
}

fn portable_blocks(message: Replay) -> List(content.Block) {
  list.flatten([
    content.text(message.thinking),
    content.text(message.text),
    list.map(message.calls, fn(call) {
      messages_request.tool_use_block(
        call.id,
        claude_name(call.name),
        call.arguments,
      )
    }),
  ])
}

/// Merge adjacent roles; Anthropic requires alternating user/assistant turns.
fn push(
  history: History,
  role: String,
  blocks: List(content.Block),
) -> History {
  case blocks, history.messages {
    [], _ -> history
    _, [Message(last, previous), ..rest] if last == role ->
      History(..history, messages: [
        Message(role, list.append(previous, blocks)),
        ..rest
      ])
    _, messages ->
      History(..history, messages: [Message(role, blocks), ..messages])
  }
}

/// Subscriptions carry the billing block and Claude Code identity; `sk-ant-api`
/// keys keep the identity so Claude Code-scoped keys do not 429 on premium
/// models, while `sk-ant-usr-` subscriber keys omit it so they are not
/// rejected as interactive Claude Code sessions.
fn system_blocks(
  auth: Auth,
  request: types.Request,
  first_user: String,
  attested: Bool,
) -> List(Json) {
  let identity = "You are Claude Code, Anthropic's official CLI for Claude."
  let billing = case auth, attested {
    Subscription(..), True -> [
      billing.billing_block(claude_code_version, first_user),
    ]
    Subscription(..), False -> [
      billing.plain_block(claude_code_version, first_user),
    ]
    ApiKey(_), _ -> []
  }
  let head = case request.options.cache {
    True -> Some(head_cache())
    False -> None
  }
  let text = fn(text, cache) {
    content.mark(content.text(text), cache) |> list.map(content.to_json)
  }
  case uses_claude_code_identity(auth) {
    True ->
      list.flatten([
        billing,
        ..case request.instructions, shared_split(request) {
          Some(_), Some(#(shared, rest)) -> [
            text(identity, None),
            text(shared, head),
            text(rest, head),
          ]
          Some(instructions), None if instructions != "" -> [
            text(identity, None),
            text(instructions, head),
          ]
          _, _ -> [text(identity, head)]
        }
      ])
    False ->
      case request.instructions, shared_split(request) {
        Some(_), Some(#(shared, rest)) ->
          list.append(text(shared, head), text(rest, head))
        Some(instructions), None -> text(instructions, head)
        None, _ -> []
      }
  }
}

fn uses_claude_code_identity(auth: Auth) -> Bool {
  case auth {
    Subscription(..) -> True
    ApiKey(key) -> !string.starts_with(key, "sk-ant-usr-")
  }
}

/// The system prompt split after the start every session shares, when a
/// cached request has both parts.
fn shared_split(request: types.Request) -> Option(#(String, String)) {
  use <- bool.guard(!request.options.cache, None)
  types.split_instructions(request)
}

fn tool_block(tool: types.Tool, last: Bool) -> Json {
  json.object([
    #("name", json.string(claude_name(tool.name))),
    #("description", json.string(tool.description)),
    #("input_schema", schema.normalize(tool.parameters)),
    // Stream the call's input as it is generated, as Claude Code does, rather
    // than after Anthropic has buffered and validated it whole.
    #("eager_input_streaming", json.bool(True)),
    ..case last {
      True -> [head_cache()]
      False -> []
    }
  ])
}

/// The images `inputs` carry, which `image_block` encodes.
fn request_images(inputs: List(types.Input)) -> List(types.Image) {
  list.flat_map(inputs, fn(input) {
    case input {
      types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
      _ -> []
    }
  })
}

fn image_block(files: files.Snapshot, image: types.Image) -> content.Block {
  let #(mime, _, _, _) = types.image_meta(image)
  content.image(case files.source(files, types.image_data(image)) {
    Ok(source) -> source
    Error(Nil) ->
      json.object([
        #("type", json.string("base64")),
        #("media_type", json.string(mime)),
        #("data", types.base64_string(types.image_data(image))),
      ])
  })
}

/// Claude cache writes use the one-hour TTL for both stable and moving
/// prefixes.
const head_ttl_seconds = 3600

const tail_ttl_seconds = 3600

/// The prefixes `encode` marks for caching: through the last tool, through
/// the shared start of the system prompt when it has one, through the system
/// prompt, and through the last input when `content.marks_tail` says it
/// carries one. Four, Anthropic's most. A request that asks for no
/// cache write carries none.
pub fn cache_marks(
  auth: Auth,
  request: types.Request,
) -> List(types.CacheMark) {
  use <- bool.guard(!request.options.cache, [])
  let tools = case request.tools {
    [] -> []
    _ -> [types.CacheMark(types.ToolsSpan, head_ttl_seconds)]
  }
  let shared = case shared_split(request) {
    Some(_) -> [types.CacheMark(types.SharedSystemSpan, head_ttl_seconds)]
    None -> []
  }
  let system = case uses_claude_code_identity(auth), request.instructions {
    False, None | False, Some("") -> []
    _, _ -> [types.CacheMark(types.SystemSpan, head_ttl_seconds)]
  }
  let tail = case list.last(request.input) {
    Ok(input) ->
      case content.marks_tail(input) {
        True -> [
          types.CacheMark(
            types.InputSpan(list.length(request.input) - 1),
            tail_ttl_seconds,
          ),
        ]
        False -> []
      }
    Error(Nil) -> []
  }
  list.flatten([tools, shared, system, tail])
}

fn head_cache() -> #(String, Json) {
  #(
    "cache_control",
    json.object([
      #("type", json.string("ephemeral")),
      #("ttl", json.string("1h")),
    ]),
  )
}

/// Maps a list, telling the mapper when it is holding the final item.
fn mark_last(items: List(a), mapper: fn(a, Bool) -> b) -> List(b) {
  case items {
    [] -> []
    [last] -> [mapper(last, True)]
    [first, ..rest] -> [mapper(first, False), ..mark_last(rest, mapper)]
  }
}

fn tail_cache() -> #(String, Json) {
  #(
    "cache_control",
    json.object([
      #("type", json.string("ephemeral")),
      #("ttl", json.string("1h")),
    ]),
  )
}

/// Albedo MCP tool names need Claude Code's MCP namespace on OAuth requests.
/// Stable aliases keep historical tool references valid across turns.
pub fn claude_name(name: String) -> String {
  case string.starts_with(name, "mcp_") {
    True -> {
      let digest =
        <<name:utf8>>
        |> crypto.hash(Sha256, _)
        |> bit_array.base16_encode
        |> string.lowercase
        |> scalars.take(16)
      "mcp__albedo__"
      <> scalars.take(scalars.drop(name, 4), 24)
      <> "_"
      <> digest
    }
    False -> canonical_name(name)
  }
}

fn canonical_name(name: String) -> String {
  let known = [
    "Read",
    "Write",
    "Edit",
    "Bash",
    "Grep",
    "Glob",
    "AskUserQuestion",
    "EnterPlanMode",
    "ExitPlanMode",
    "KillShell",
    "NotebookEdit",
    "Skill",
    "Task",
    "TaskOutput",
    "TodoWrite",
    "WebFetch",
    "WebSearch",
  ]
  known
  |> list.find(fn(canonical) {
    string.lowercase(canonical) == string.lowercase(name)
  })
  |> result.unwrap(name)
}
