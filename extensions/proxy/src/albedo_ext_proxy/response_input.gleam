//// What a Responses request adds to its conversation: its `input` items, read
//// into the messages every route shares (`chat.Read`). A reply the client
//// sends back names the response that holds its native output.

import albedo_ext_proxy/chains
import albedo_ext_proxy/chat
import albedo_model as types
import albedo_sdk/http_api as api
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// One input item. Reasoning a client echoes back names, in its
/// `encrypted_content`, the response it came from (`reasoning_item`). That
/// response replays its own native output, so the text shown is dropped.
pub opaque type Item {
  Said(role: String, parts: List(Part))
  Called(types.ToolCall)
  Answered(call_id: String, text: String, images: List(types.Image))
  Reasoned(response: Option(String))
}

type Part {
  Text(String)
  Media(types.Image)
}

/// The items of `input`; a string is one user message.
pub fn items_decoder() -> decode.Decoder(List(Item)) {
  decode.one_of(
    decode.string |> decode.map(fn(text) { [Said("user", [Text(text)])] }),
    [decode.list(decoder())],
  )
}

fn decoder() -> decode.Decoder(Item) {
  use kind <- decode.optional_field("type", "message", decode.string)
  case kind {
    "message" -> {
      use role <- decode.field(
        "role",
        enum_string(["user", "assistant", "system", "developer"]),
      )
      use parts <- decode.field(
        "content",
        decode.one_of(decode.string |> decode.map(fn(text) { [Text(text)] }), [
          decode.list(part_decoder()),
        ]),
      )
      case role, list.any(parts, is_media) {
        "user", _ | _, False -> decode.success(Said(role, parts))
        _, True ->
          decode.failure(
            Reasoned(None),
            "images and audio only in user messages",
          )
      }
    }
    "function_call" -> {
      use call_id <- decode.field("call_id", api.bounded_string(270_000, True))
      use name <- decode.field("name", api.bounded_string(256, True))
      use arguments <- decode.field("arguments", decode.string)
      decode.success(Called(types.ToolCall(call_id, name, arguments)))
    }
    "function_call_output" -> {
      use call_id <- decode.field("call_id", api.bounded_string(270_000, True))
      use parts <- decode.field(
        "output",
        decode.one_of(decode.string |> decode.map(fn(text) { [Text(text)] }), [
          decode.list(part_decoder()),
        ]),
      )
      decode.success(Answered(call_id, text(parts), media(parts)))
    }
    "reasoning" -> {
      use carried <- decode.optional_field(
        "encrypted_content",
        None,
        decode.optional(decode.string),
      )
      decode.success(Reasoned(option.then(carried, response_id)))
    }
    other ->
      decode.failure(
        Reasoned(None),
        "message, function_call, function_call_output or reasoning item, got "
          <> other,
      )
  }
}

/// The response id a reasoning item carries; another provider's encrypted
/// reasoning is none of the proxy's.
fn response_id(carried: String) -> Option(String) {
  case carried {
    "resp_" <> random ->
      case string.code_unit_size(random) == 32 {
        True -> Some(carried)
        False -> None
      }
    _ -> None
  }
}

fn part_decoder() -> decode.Decoder(Part) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "input_text" | "output_text" | "text" ->
      decode.field("text", decode.string, fn(text) {
        decode.success(Text(text))
      })
    "refusal" ->
      decode.field("refusal", decode.string, fn(text) {
        decode.success(Text(text))
      })
    "input_image" -> {
      use url <- decode.optional_field(
        "image_url",
        None,
        decode.optional(decode.string),
      )
      case url {
        Some(url) ->
          case chat.data_image(url) {
            Ok(image) -> decode.success(Media(image))
            Error(reason) -> decode.failure(Text(""), reason)
          }
        None ->
          decode.failure(
            Text(""),
            "input_image with a base64 data url in image_url: the Responses route takes no file ids",
          )
      }
    }
    "input_audio" -> {
      use url <- decode.field("audio_url", decode.string)
      case chat.data_audio(url) {
        Ok(clip) -> decode.success(Media(clip))
        Error(reason) -> decode.failure(Text(""), reason)
      }
    }
    other ->
      decode.failure(
        Text(""),
        "input_text, input_image, input_audio, output_text or refusal part, got "
          <> other,
      )
  }
}

fn is_media(part: Part) -> Bool {
  case part {
    Media(_) -> True
    Text(_) -> False
  }
}

fn text(parts: List(Part)) -> String {
  list.filter_map(parts, fn(part) {
    case part {
      Text(text) -> Ok(text)
      Media(_) -> Error(Nil)
    }
  })
  |> string.join("\n")
}

fn media(parts: List(Part)) -> List(types.Image) {
  list.filter_map(parts, fn(part) {
    case part {
      Media(image) -> Ok(image)
      Text(_) -> Error(Nil)
    }
  })
}

/// The leading system and developer messages of a chain's first input,
/// which are its instructions from then on, and the input after them.
/// Anywhere else they are notes where the client put them.
pub fn leading_system(input: List(Item)) -> #(Option(String), List(Item)) {
  let #(leading, rest) =
    list.split_while(input, fn(item) {
      case item {
        Said("system", _) | Said("developer", _) -> True
        _ -> False
      }
    })
  let texts =
    list.filter_map(leading, fn(item) {
      case item {
        Said(_, parts) -> Ok(text(parts))
        _ -> Error(Nil)
      }
    })
  #(joined(texts), rest)
}

pub fn joined(texts: List(String)) -> Option(String) {
  case texts {
    [] -> None
    texts -> Some(string.join(texts, "\n\n"))
  }
}

pub fn says_assistant(item: Item) -> Bool {
  case item {
    Said("assistant", _) | Called(_) -> True
    _ -> False
  }
}

/// A message of the new input: as the client wrote it, or a reply it sent
/// back that `response` holds the native output of.
pub opaque type Read {
  Fresh(chat.Read)
  Echo(response: String, portable: chat.Read)
}

/// The responses whose output `items` and the `chain` they continue send
/// back.
pub fn echoes(items: List(Item), chain: List(chains.Response)) -> List(String) {
  list.filter_map(items, fn(item) {
    case item {
      Reasoned(Some(response)) -> Ok(response)
      _ -> Error(Nil)
    }
  })
  |> list.append(chains.echoes(chain))
}

pub fn replayed(read: Read, outputs: chains.Outputs) -> chat.Read {
  case read {
    Fresh(read) -> read
    Echo(..) ->
      list.flat_map(added(read), chains.added_entries(_, outputs))
      |> chat.restored
  }
}

pub fn added(read: Read) -> List(chains.Added) {
  case read {
    Fresh(read) -> list.map(chat.inputs_of(read), chains.Said)
    Echo(response, portable) -> [
      chains.Echoed(response, chat.inputs_of(portable)),
    ]
  }
}

/// The new input as the conversation's messages. The items of one reply,
/// between two inputs the client wrote, are one turn when its reasoning says
/// which response it was. Otherwise an assistant message and the function
/// calls after it are.
pub fn reads(items: List(Item)) -> Result(List(Read), String) {
  read_items(items, [])
}

/// The items of the reply that opens `items`, and those after it. A reply
/// ends where another response's reasoning begins.
fn reply(
  items: List(Item),
  response: Option(String),
  taken: List(Item),
) -> #(Option(String), List(Item), List(Item)) {
  case items {
    [Reasoned(Some(other)), ..] if response != None && response != Some(other) -> #(
      response,
      list.reverse(taken),
      items,
    )
    [Reasoned(Some(_) as named), ..rest] -> reply(rest, named, taken)
    [Reasoned(None), ..rest] -> reply(rest, response, taken)
    [Said("assistant", _) as item, ..rest] | [Called(_) as item, ..rest] ->
      reply(rest, response, [item, ..taken])
    rest -> #(response, list.reverse(taken), rest)
  }
}

/// A reply's portable form: its text, then its calls.
fn portable_reply(items: List(Item)) -> Result(chat.Read, String) {
  let #(parts, calls) =
    list.fold(items, #([], []), fn(acc, item) {
      case item {
        Said(_, parts) -> #(list.append(acc.0, parts), acc.1)
        Called(call) -> #(acc.0, list.append(acc.1, [call]))
        Answered(..) | Reasoned(_) -> acc
      }
    })
  case parts, calls {
    [], [] -> Ok(chat.portable([]))
    _, _ -> chat.assistant_read(text(parts), "", calls)
  }
}

fn read_items(
  items: List(Item),
  acc: List(Read),
) -> Result(List(Read), String) {
  case reply(items, None, []) {
    #(Some(response), said, rest) -> {
      use portable <- result.try(portable_reply(said))
      read_items(rest, [Echo(response, portable), ..acc])
    }
    #(None, _, _) -> read_item(items, acc)
  }
}

fn read_item(items: List(Item), acc: List(Read)) -> Result(List(Read), String) {
  case items {
    [] -> Ok(list.reverse(acc))
    [Reasoned(_), ..rest] -> read_items(rest, acc)
    [Said("user", parts), ..rest] -> {
      let said = case media(parts) {
        [] -> types.User(text(parts))
        images -> types.UserImage(text(parts), images)
      }
      read_items(rest, [Fresh(chat.portable([said])), ..acc])
    }
    [Said("assistant", parts), ..rest] -> {
      let #(calls, rest) = calls(rest, [])
      use read <- result.try(chat.assistant_read(text(parts), "", calls))
      read_items(rest, [Fresh(read), ..acc])
    }
    [Said(_, parts), ..rest] ->
      read_items(rest, [Fresh(chat.system_note(text(parts))), ..acc])
    [Called(_), ..] -> {
      let #(calls, rest) = calls(items, [])
      use read <- result.try(chat.assistant_read("", "", calls))
      read_items(rest, [Fresh(read), ..acc])
    }
    [Answered(call_id, output, images), ..rest] ->
      read_items(rest, [
        Fresh(chat.portable([chat.tool_output(call_id, output, images)])),
        ..acc
      ])
  }
}

/// The function calls at the head of `items`, and the items after them.
fn calls(
  items: List(Item),
  acc: List(types.ToolCall),
) -> #(List(types.ToolCall), List(Item)) {
  case items {
    [Called(call), ..rest] -> calls(rest, [call, ..acc])
    [Reasoned(_), ..rest] -> calls(rest, acc)
    rest -> #(list.reverse(acc), rest)
  }
}

fn enum_string(values: List(String)) -> decode.Decoder(String) {
  use value <- decode.then(decode.string)
  case list.contains(values, value) {
    True -> decode.success(value)
    False -> decode.failure(value, "supported value")
  }
}
