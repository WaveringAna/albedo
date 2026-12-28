//// Runs the one-shot `albedo_macos_messages.py` helper and enforces scope on
//// both outbound requests and returned chat/message rows.

import albedo_ext_macos_messages/config.{
  type Config, type ReadTarget, type SendDestination,
}
import albedo_ext_macos_messages/generated/unreferenced as codec
import albedo_ext_macos_messages/target
import albedo_sdk/helper
import albedo_sdk/platform
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const helper_script = "runtime/process/albedo_macos_messages.py"

const helper_label = "macos-messages"

const helper_timeout_ms = 15_000

/// Typed error returned by the helper bridge.
pub type BridgeError {
  /// Definite pre-send refusal (permission denied, missing target, invalid input).
  Definite(code: String, message: String)
  /// Uncertain failure (timeout, crash, invalid output after send started).
  Uncertain(code: String, message: String)
}

/// Runs a `status` probe and augments it with configured scope metadata.
pub fn status(cfg: Config) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let request =
    codec.StatusRequest(
      db_path:,
      address_book_dir: config.effective_address_book_path(cfg),
    )
  use reply <- result.map(call_helper(
    codec.encode_status_request(request),
    codec.status_payload_decoder(),
    "status",
  ))
  codec.encode_status_result(codec.StatusResult(
    platform: platform.name(platform.MacOS),
    db_path: reply.db_path,
    db_readable: reply.db_readable,
    db_error: option.flatten(reply.db_error),
    contacts_readable: option.unwrap(reply.contacts_readable, False),
    osascript_available: reply.osascript_available,
    read_scope: config.read_scope_name(cfg.read_scope),
    send_scope: config.send_scope_name(cfg.send_scope),
    allow_read_aliases: dict.keys(cfg.allow_read),
    allow_send_aliases: dict.keys(cfg.allow_send),
    max_messages: cfg.max_messages,
    max_sends_per_hour: cfg.max_sends_per_hour,
  ))
}

/// Lists in-scope Apple Contacts entries and re-verifies every handle against `cfg`.
pub fn contacts(
  cfg: Config,
  limit: Int,
  query: Option(String),
) -> Result(Json, BridgeError) {
  let request =
    codec.ContactsRequest(
      address_book_dir: config.effective_address_book_path(cfg),
      limit:,
      query:,
      scope: contact_scope(cfg),
    )
  use reply <- result.map(call_helper(
    codec.encode_contacts_request(request),
    codec.contacts_payload_decoder(),
    "contacts",
  ))
  let filtered =
    reply.contacts
    |> list.filter_map(filter_contact(cfg, _))
    |> list.take(limit)
  json.array(filtered, codec.encode_contact_result)
}

/// Lists in-scope chats and re-verifies every returned row against `cfg`.
pub fn chats(
  cfg: Config,
  limit: Int,
  query: Option(String),
) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let request =
    codec.ChatsRequest(
      db_path:,
      address_book_dir: config.effective_address_book_path(cfg),
      limit:,
      query:,
      scope: read_scope(cfg),
    )
  use reply <- result.map(call_helper(
    codec.encode_chats_request(request),
    codec.chats_payload_decoder(),
    "chats",
  ))
  let filtered =
    reply.chats
    |> list.filter(fn(chat) {
      config.chat_readable(cfg, chat.guid, chat.identifier, chat.is_group)
    })
    |> list.take(limit)
  json.array(filtered, fn(chat) {
    let header =
      chat_result(
        cfg,
        chat.guid,
        chat.identifier,
        chat.display_name,
        chat.service,
        chat.is_group,
        chat.participants,
        chat.participant_names,
      )
    codec.encode_chat_result(
      codec.ChatResult(
        ..header,
        last_message_at: Some(option.flatten(chat.last_message_at)),
        last_message_preview: Some(option.flatten(chat.last_message_preview)),
      ),
    )
  })
}

/// Reads messages from one authorized target and re-verifies chat scope.
pub fn read(
  cfg: Config,
  read_target: ReadTarget,
  limit: Int,
  before: Option(String),
  after: Option(String),
) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let #(chat_guid, handle, group_id) = target_fields(Some(read_target))
  let request =
    codec.ReadRequest(
      db_path:,
      address_book_dir: config.effective_address_book_path(cfg),
      limit:,
      before:,
      after:,
      scope: read_scope(cfg),
      chat_guid:,
      handle:,
      group_id:,
    )
  use reply <- result.try(call_helper(
    codec.encode_read_request(request),
    codec.read_payload_decoder(),
    "read",
  ))
  let chat = reply.chat
  case config.chat_readable(cfg, chat.guid, chat.identifier, chat.is_group) {
    False ->
      Error(Definite(
        "denied",
        "chat is outside the configured macos-messages readScope",
      ))
    True -> {
      let header =
        chat_result(
          cfg,
          chat.guid,
          chat.identifier,
          chat.display_name,
          chat.service,
          chat.is_group,
          chat.participants,
          chat.participant_names,
        )
      Ok(
        codec.encode_read_result(codec.ReadResult(
          chat: header,
          messages: list.map(reply.messages, message_result),
        )),
      )
    }
  }
}

/// Searches messages across in-scope chats (or one authorized chat).
pub fn search(
  cfg: Config,
  query: String,
  read_target: Option(ReadTarget),
  limit: Int,
) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let #(chat_guid, handle, group_id) = target_fields(read_target)
  let request =
    codec.SearchRequest(
      db_path:,
      address_book_dir: config.effective_address_book_path(cfg),
      query:,
      limit:,
      scope: read_scope(cfg),
      chat_guid:,
      handle:,
      group_id:,
    )
  use reply <- result.map(call_helper(
    codec.encode_search_request(request),
    codec.search_payload_decoder(),
    "search",
  ))
  let filtered =
    reply.matches
    |> list.filter(fn(item) {
      let #(identifier, is_group) = parse_guid_parts(item.chat_guid)
      config.chat_readable(cfg, item.chat_guid, identifier, is_group)
    })
    |> list.take(limit)
  json.array(filtered, fn(item) {
    codec.encode_message_result(message_result(item))
  })
}

/// Sends one message via `Messages.app` AppleScript.
pub fn send(
  destination: SendDestination,
  text: String,
) -> Result(Json, BridgeError) {
  let #(target_kind, target_value, service) = case destination {
    config.ToChat(guid) -> #("chat", guid, None)
    config.ToHandle(handle, svc) -> #("handle", handle, svc)
  }
  let request =
    codec.SendRequest(target_kind:, target: target_value, service:, text:)
  use reply <- result.map(call_helper(
    codec.encode_send_request(request),
    codec.send_payload_decoder(),
    "send",
  ))
  codec.encode_send_result(codec.SendResult(
    sent: True,
    target_kind: reply.target_kind,
    target: reply.target,
    service: reply.service,
  ))
}

fn database_path(cfg: Config) -> Result(String, BridgeError) {
  config.effective_database_path(cfg)
  |> result.map_error(Definite("unavailable", _))
}

fn target_fields(
  read_target: Option(ReadTarget),
) -> #(Option(String), Option(String), Option(String)) {
  case read_target {
    Some(config.ByChatGuid(guid)) -> #(Some(guid), None, None)
    Some(config.ByHandle(handle)) -> #(None, Some(handle), None)
    Some(config.ByGroupId(id)) -> #(None, None, Some(id))
    None -> #(None, None, None)
  }
}

fn read_scope(cfg: Config) -> codec.ReadScope {
  let #(handles, guids, group_ids) =
    dict.values(cfg.allow_read)
    |> list.fold(#([], [], []), fn(acc, entry) {
      case entry {
        target.DirectHandle(normalized, _) -> #(
          [normalized, ..acc.0],
          acc.1,
          acc.2,
        )
        target.ChatGuid(guid, _) -> #(acc.0, [guid, ..acc.1], acc.2)
        target.GroupChatId(id) -> #(acc.0, acc.1, [id, ..acc.2])
      }
    })
  codec.ReadScope(
    mode: config.read_scope_name(cfg.read_scope),
    handles:,
    guids:,
    group_ids:,
  )
}

fn contact_scope(cfg: Config) -> codec.ContactScope {
  case config.contact_scope_open(cfg) {
    True -> codec.ContactScope(mode: "open", handles: [])
    False -> {
      let handles =
        list.append(dict.values(cfg.allow_read), dict.values(cfg.allow_send))
        |> list.filter_map(fn(entry) {
          case entry {
            target.DirectHandle(normalized, _) -> Ok(normalized)
            _ -> Error(Nil)
          }
        })
      codec.ContactScope(mode: "allowlist", handles:)
    }
  }
}

fn call_helper(
  payload: Json,
  decoder: decode.Decoder(a),
  operation: String,
) -> Result(a, BridgeError) {
  use raw <- result.try(run_helper(payload))
  decode.run(raw, decoder)
  |> result.replace_error(Uncertain(
    "failed",
    "unexpected " <> operation <> " payload from helper",
  ))
}

fn run_helper(payload: Json) -> Result(Dynamic, BridgeError) {
  let request = json.to_string(payload)
  case helper.run(helper_script, helper_label, request, helper_timeout_ms) {
    helper.Exited(0, output) -> parse_envelope(output)
    helper.Exited(_, output) ->
      case parse_envelope(output) {
        Error(error) -> Error(error)
        Ok(_) ->
          Error(Uncertain("failed", "macOS Messages helper exited unexpectedly"))
      }
    helper.TimedOut ->
      Error(Uncertain(
        "timeout",
        "macOS Messages helper timed out; inspect Messages before retrying",
      ))
    helper.Overflowed(_) ->
      Error(Definite(
        "overloaded",
        "macOS Messages response exceeded the size limit; request fewer messages",
      ))
    helper.StartFailed(reason) -> Error(Definite("unavailable", reason))
  }
}

fn parse_envelope(output: String) -> Result(Dynamic, BridgeError) {
  let decoder = {
    use status <- decode.then(codec.envelope_status_decoder())
    case status.ok {
      True ->
        decode.map(codec.success_payload_decoder(), fn(reply) { Ok(reply.data) })
      False ->
        decode.map(codec.failure_payload_decoder(), fn(reply) {
          Error(classify_helper_error(
            option.unwrap(reply.code, "helper_error"),
            option.unwrap(reply.message, "macOS Messages helper failed"),
          ))
        })
    }
  }
  case json.parse(output, decoder) {
    Ok(Ok(data)) -> Ok(data)
    Ok(Error(error)) -> Error(error)
    Error(_) ->
      Error(Uncertain("failed", "macOS Messages helper returned invalid JSON"))
  }
}

fn classify_helper_error(code: String, message: String) -> BridgeError {
  case code {
    "send_timeout" -> Uncertain("timeout", message)
    "permission_denied" | "automation_denied" -> Definite("denied", message)
    "chat_not_found" | "target_not_found" | "db_missing" ->
      Definite("not_found", message)
    "invalid_timestamp"
    | "invalid_query"
    | "invalid_send"
    | "invalid_request" -> Definite("invalid", message)
    "unknown_op" -> Definite("unknown_method", message)
    "db_error" | "account_unavailable" -> Definite("unavailable", message)
    _ -> Definite("failed", message)
  }
}

fn filter_contact(
  cfg: Config,
  entry: codec.ContactPayload,
) -> Result(codec.ContactResult, Nil) {
  let phones =
    option.unwrap(entry.phones, [])
    |> list.filter(config.handle_in_contact_scope(cfg, _))
  let emails =
    option.unwrap(entry.emails, [])
    |> list.filter(config.handle_in_contact_scope(cfg, _))
  case phones, emails {
    [], [] -> Error(Nil)
    _, _ ->
      Ok(codec.ContactResult(
        name: entry.name,
        nickname: option.unwrap(entry.nickname, ""),
        organization: option.unwrap(entry.organization, ""),
        phones:,
        emails:,
      ))
  }
}

fn chat_result(
  cfg: Config,
  guid: String,
  identifier: String,
  display_name: String,
  service: String,
  is_group: Bool,
  participants: List(String),
  participant_names: Option(dict.Dict(String, String)),
) -> codec.ChatResult {
  codec.ChatResult(
    guid:,
    identifier:,
    alias: config.alias_for_chat(cfg, guid, identifier, is_group),
    display_name:,
    service:,
    is_group:,
    participants:,
    participant_names: option.unwrap(participant_names, dict.new()),
    last_message_at: None,
    last_message_preview: None,
  )
}

fn message_result(entry: codec.MessagePayload) -> codec.MessageResult {
  codec.MessageResult(
    guid: entry.guid,
    chat_guid: entry.chat_guid,
    sender: entry.sender,
    sender_name: option.flatten(entry.sender_name),
    is_from_me: entry.is_from_me,
    timestamp: option.flatten(entry.timestamp),
    text: entry.text,
    attachments: option.unwrap(entry.attachments, []),
    reaction: option.flatten(entry.reaction)
      |> option.map(fn(reaction) {
        codec.ReactionResult(
          action: reaction.action,
          kind: reaction.kind,
          target_guid: option.flatten(reaction.target_guid),
        )
      }),
    reply_to_guid: option.flatten(entry.reply_to_guid),
  )
}

fn parse_guid_parts(guid: String) -> #(String, Bool) {
  case string.split_once(guid, ";+;") {
    Ok(#(_, identifier)) -> #(identifier, True)
    Error(_) ->
      case string.split_once(guid, ";-;") {
        Ok(#(_, identifier)) -> #(identifier, False)
        Error(_) -> #(guid, False)
      }
  }
}
