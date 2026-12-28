//// What a Responses request adds to its conversation: its `input` items, read
//// into the messages every route shares (`chat.Read`). A reply the client
//// sends back names the response that holds its native output.

import albedo_ext_proxy/chains
import albedo_ext_proxy/chat
import albedo_ext_proxy/request
import albedo_model as types
import albedo_wire/proxy as wire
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
pub fn items(
  input: Option(wire.ProxyResponsesRequestInput),
) -> Result(List(Item), String) {
  case input {
    None -> Ok([])
    Some(wire.ProxyResponsesRequestInputString(text)) ->
      Ok([Said("user", [Text(text)])])
    Some(wire.ProxyResponsesRequestInputList(rows)) ->
      request.indexed(rows, "input", item)
  }
}

fn item(value: wire.ProxyInputItem, path: String) -> Result(Item, String) {
  case value {
    wire.ProxyInputItemProxyInputMessage(message) -> {
      use parts <- result.try(parts(message.content, path <> ".content"))
      case message.role, list.any(parts, is_media) {
        wire.ProxyInputMessageRoleUser, _ | _, False ->
          Ok(Said(wire.proxy_input_message_role_to_string(message.role), parts))
        _, True ->
          Error(request.invalid(path, "images and audio only in user messages"))
      }
    }
    wire.ProxyInputItemProxyFunctionCall(call) -> {
      use _ <- result.try(request.nonblank(path <> ".call_id", call.call_id))
      use _ <- result.try(request.nonblank(path <> ".name", call.name))
      Ok(Called(types.ToolCall(call.call_id, call.name, call.arguments)))
    }
    wire.ProxyInputItemProxyFunctionOutput(output) -> {
      use _ <- result.try(request.nonblank(path <> ".call_id", output.call_id))
      use parts <- result.map(parts(output.output, path <> ".output"))
      Answered(output.call_id, text(parts), media(parts))
    }
    wire.ProxyInputItemProxyInputReasoning(reasoning) ->
      Ok(
        Reasoned(option.then(
          option.flatten(reasoning.encrypted_content),
          response_id,
        )),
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

fn parts(
  content: wire.ProxyInputContent,
  path: String,
) -> Result(List(Part), String) {
  case content {
    wire.ProxyInputContentString(text) -> Ok([Text(text)])
    wire.ProxyInputContentList(parts) ->
      list.try_map(parts, part)
      |> result.replace_error(request.invalid(path, "String"))
  }
}

fn part(value: wire.ProxyInputPart) -> Result(Part, String) {
  case value {
    wire.ProxyInputPartInputText(text, _)
    | wire.ProxyInputPartOutputText(text, _)
    | wire.ProxyInputPartText(text, _)
    | wire.ProxyInputPartRefusal(text, _) -> Ok(Text(text))
    wire.ProxyInputPartInputImage(url, _) ->
      chat.data_image(url) |> result.map(Media)
    wire.ProxyInputPartInputAudio(url, _) ->
      chat.data_audio(url) |> result.map(Media)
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
