import albedo_ext_discord/messages/refs
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Location {
  Location(bot: String, channel: Int, message: Int)
}

pub type MessageMedia {
  Attachment
  Sticker
}

pub type Target {
  MessageAsset(location: Location, kind: MessageMedia, id: String)
  CustomEmote(id: String, animated: Bool)
}

pub type Emote {
  Emote(name: String, animated: Bool, ref: String)
}

const prefix = "discord-media."

pub fn encode(
  location: Location,
  kind: MessageMedia,
  id: String,
) -> Option(String) {
  use <- bool.guard(when: !refs.snowflake(id), return: None)
  Some(
    encode_parts([
      location.bot,
      int.to_string(location.channel),
      int.to_string(location.message),
      kind_name(kind),
      id,
    ]),
  )
}

pub fn kind_name(kind: MessageMedia) -> String {
  case kind {
    Attachment -> "attachment"
    Sticker -> "sticker"
  }
}

fn encode_parts(parts: List(String)) -> String {
  prefix
  <> {
    parts
    |> string.join(":")
    |> bit_array.from_string
    |> bit_array.base64_url_encode(False)
  }
}

pub fn parse(written: String, bot: String) -> Result(Target, Nil) {
  use encoded <- result.try(case written {
    "discord-media." <> tail ->
      case string.code_unit_size(tail) <= 160 {
        True -> Ok(tail)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  })
  use bytes <- result.try(bit_array.base64_url_decode(encoded))
  use text <- result.try(bit_array.to_string(bytes))
  case string.split(text, ":") {
    [owner, channel, message, kind, id] if owner == bot -> {
      use channel <- result.try(positive(channel))
      use message <- result.try(positive(message))
      let location = Location(bot, channel, message)
      case refs.snowflake(id), kind {
        True, "attachment" -> Ok(MessageAsset(location, Attachment, id))
        True, "sticker" -> Ok(MessageAsset(location, Sticker, id))
        _, _ -> Error(Nil)
      }
    }
    [kind, id] ->
      case refs.snowflake(id), kind {
        True, "emote" -> Ok(CustomEmote(id, False))
        True, "animated" -> Ok(CustomEmote(id, True))
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn positive(text: String) -> Result(Int, Nil) {
  use number <- result.try(int.parse(text))
  case
    number > 0
    && number <= 9_223_372_036_854_775_807
    && int.to_string(number) == text
  {
    True -> Ok(number)
    False -> Error(Nil)
  }
}

pub fn emotes(content: String) -> List(Emote) {
  case string.split(content, "<") {
    [_, ..parts] -> parts |> list.filter_map(emote) |> list.unique
    [] -> []
  }
}

fn emote(part: String) -> Result(Emote, Nil) {
  use #(animated, part) <- result.try(case part {
    ":" <> rest -> Ok(#(False, rest))
    "a:" <> rest -> Ok(#(True, rest))
    _ -> Error(Nil)
  })
  use #(markup, _) <- result.try(string.split_once(part, ">"))
  use #(name, id) <- result.try(string.split_once(markup, ":"))
  case valid_name(name) && refs.snowflake(id) {
    False -> Error(Nil)
    True -> {
      let kind = case animated {
        True -> "animated"
        False -> "emote"
      }
      Ok(Emote(name, animated, encode_parts([kind, id])))
    }
  }
}

fn valid_name(name: String) -> Bool {
  let size = string.code_unit_size(name)
  size > 0
  && size <= 32
  && list.all(string.to_graphemes(name), fn(char) {
    string.contains(
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_",
      char,
    )
  })
}
