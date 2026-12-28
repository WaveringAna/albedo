//// A reply the provider's filter blocked, as each wire carries it, streamed and
//// whole, with and without text before the block. The defects: a block that
//// reads as a finished answer, one that loses why the provider blocked it, a
//// stream whose explanation differs from its whole form, and a call the block
//// overrode left open.

import albedo_ext_proxy/chat
import albedo_ext_proxy/messages
import albedo_ext_proxy/responses
import albedo_model as types
import albedo_model/replay
import albedo_wire/proxy as wire
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

const token = "0123456789abcdef0123456789abcdef"

const reply = chat.Reply("reply_1", 0, "p/m")

const why = types.ContentFiltered(Some("cyber"), Some("not allowed"))

pub fn chat_completions_says_content_filter_and_why_test() -> Nil {
  use text <- list.each(["", "part"])
  let whole = read(chat.completion(reply, turn(text, why)))
  assert field(whole, "choices", first_choice(["finish_reason"]))
    == "content_filter"
  assert field(whole, "choices", first_choice(["message", "refusal"]))
    == "cyber: not allowed"
  let #(_, chunks) =
    chat.closing(reply, chat.calls(token), turn(text, why), False)
  let assert [said, ended] = list.map(chunks, read)
  assert field(said, "choices", first_choice(["delta", "refusal"]))
    == "cyber: not allowed"
  assert field(ended, "choices", first_choice(["finish_reason"]))
    == "content_filter"
}

/// Chat Completions and Responses have no field for the category, so it goes
/// in front of the explanation.
pub fn the_openai_wires_put_the_category_in_the_reason_test() -> Nil {
  assert chat.blocked_text(types.ContentFiltered(Some("SAFETY"), None))
    == Some("SAFETY")
  assert chat.blocked_text(why) == Some("cyber: not allowed")
  assert chat.blocked_text(types.ContentFiltered(None, Some("not allowed")))
    == Some("not allowed")
  assert chat.blocked_text(types.ContentFiltered(None, None)) == None
  assert chat.blocked_text(types.Complete) == None
  let #(_, chunks) =
    chat.closing(
      reply,
      chat.calls(token),
      turn("", types.ContentFiltered(None, None)),
      False,
    )
  let assert [ended] = list.map(chunks, read)
  assert field(ended, "choices", first_choice(["finish_reason"]))
    == "content_filter"
}

pub fn messages_says_refusal_with_its_details_test() -> Nil {
  use text <- list.each(["", "part"])
  use #(finish, details) <- list.each([
    #(why, #(Some("cyber"), Some("not allowed"))),
    #(types.ContentFiltered(None, None), #(None, None)),
  ])
  let whole = read(messages.message(reply, turn(text, finish)))
  assert field(whole, "stop_reason", decode.string) == "refusal"
  assert field(whole, "stop_details", details_decoder()) == details
  let #(_, events) =
    messages.closing(messages.stream(token), reply, turn(text, finish))
  let assert [_start, delta, _stop] =
    list.map(events, fn(event) { read(wire.encode_proxy_message_event(event)) })
  assert field(delta, "delta", decode.at(["stop_reason"], decode.string))
    == "refusal"
  assert field(delta, "delta", decode.at(["stop_details"], details_decoder()))
    == details
}

pub fn messages_gives_no_details_for_another_stop_test() -> Nil {
  let whole = read(messages.message(reply, turn("done", types.Complete)))
  assert field(whole, "stop_details", decode.optional(decode.dynamic)) == None
}

/// A block after a whole call overrides it: the turn keeps no call, and the
/// block the client already saw is still stopped.
pub fn messages_stops_a_call_the_block_overrode_test() -> Nil {
  let #(stream, _) =
    messages.delta(
      messages.stream(token),
      reply,
      types.CallStarted(3, "toolu_1", "bash"),
    )
  let #(_, events) = messages.closing(stream, reply, turn("", why))
  assert list.map(events, wire.get_proxy_message_event_tag)
    == ["content_block_stop", "message_delta", "message_stop"]
}

pub fn responses_is_incomplete_with_a_refusal_part_test() -> Nil {
  use text <- list.each(["", "part"])
  let assert Ok(raw) =
    json.parse("{\"model\":\"p/m\",\"input\":\"hi\"}", decode.dynamic)
  let assert Ok(request) = responses.parse(raw)
  let assert Ok(prepared) = responses.prepare(request, [], dict.new(), "resp_1")
  let whole = read(responses.response(reply, prepared.asked, turn(text, why)))
  check_blocked(whole, text)

  let #(stream, _) = responses.opening(responses.stream(prepared.asked), reply)
  let #(stream, streamed) = case text {
    "" -> #(stream, [])
    text -> responses.delta(stream, types.TextDelta(0, 0, text))
  }
  let #(_, closing) = responses.closing(stream, reply, turn(text, why))
  let events = list.append(streamed, closing)
  let assert Ok(last) = list.last(events)
  assert wire.get_proxy_event_tag(last) == "response.incomplete"
  check_blocked(
    field(read(wire.encode_proxy_event(last)), "response", decode.dynamic),
    text,
  )
  // The reasoning item that names the stored reply, then one message item,
  // each opened once and closed once. The message's last part is the refusal.
  let named = fn(name) {
    list.count(events, fn(event) { wire.get_proxy_event_tag(event) == name })
  }
  assert named("response.output_item.added") == 2
  assert named("response.output_item.done") == 2
  let position = case text {
    "" -> 0
    _ -> 1
  }
  let refusals =
    list.filter(events, fn(event) {
      string.starts_with(wire.get_proxy_event_tag(event), "response.refusal.")
    })
  assert list.map(refusals, fn(event) {
      #(
        wire.get_proxy_event_tag(event),
        field(read(wire.encode_proxy_event(event)), "content_index", decode.int),
      )
    })
    == [
      #("response.refusal.delta", position),
      #("response.refusal.done", position),
    ]
}

/// The specification leaves an incomplete response's reason open, so a stop
/// with no name of its own on this wire is not reported as completed.
pub fn responses_names_a_stop_it_has_no_word_for_test() -> Nil {
  let assert Ok(raw) =
    json.parse("{\"model\":\"p/m\",\"input\":\"hi\"}", decode.dynamic)
  let assert Ok(request) = responses.parse(raw)
  let assert Ok(prepared) = responses.prepare(request, [], dict.new(), "resp_1")
  let whole =
    read(responses.response(
      reply,
      prepared.asked,
      turn("part", types.OtherFinish("pause_turn")),
    ))
  assert field(whole, "status", decode.string) == "incomplete"
  assert field(
      whole,
      "incomplete_details",
      decode.at(["reason"], decode.string),
    )
    == "pause_turn"
}

fn check_blocked(response: Dynamic, text: String) -> Nil {
  assert field(response, "status", decode.string) == "incomplete"
  assert field(
      response,
      "incomplete_details",
      decode.at(["reason"], decode.string),
    )
    == "content_filter"
  let part = {
    use kind <- decode.field("type", decode.string)
    let name = case kind {
      "refusal" -> "refusal"
      _ -> "text"
    }
    use said <- decode.field(name, decode.string)
    decode.success(#(kind, said))
  }
  // The stored reply names itself first (`responses.carry`), then the block.
  let assert [#("reasoning", []), #("message", parts)] =
    field(
      response,
      "output",
      decode.list({
        use kind <- decode.field("type", decode.string)
        use parts <- decode.field("content", decode.list(part))
        decode.success(#(kind, parts))
      }),
    )
  assert parts
    == case text {
      "" -> [#("refusal", "cyber: not allowed")]
      text -> [#("output_text", text), #("refusal", "cyber: not allowed")]
    }
  Nil
}

fn turn(text: String, finish: types.Finish) -> types.Turn {
  let assert Ok(item) =
    types.replay_from_json(
      types.ChatCompletions,
      replay.message(json.string(text), "", None, []),
    )
  types.Turn(
    response_id: None,
    output: [item],
    tool_calls: [],
    usage: None,
    finish:,
    thought_ms: None,
    call_indices: [],
    thread: None,
  )
}

fn details_decoder() -> decode.Decoder(#(Option(String), Option(String))) {
  use category <- decode.field("category", decode.optional(decode.string))
  use explanation <- decode.field("explanation", decode.optional(decode.string))
  decode.success(#(category, explanation))
}

fn first_choice(path: List(String)) -> decode.Decoder(String) {
  use values <- decode.then(decode.list(decode.at(path, decode.string)))
  let assert [value] = values
  decode.success(value)
}

fn read(value: Json) -> Dynamic {
  let assert Ok(value) = json.parse(json.to_string(value), decode.dynamic)
  value
}

fn field(value: Dynamic, name: String, decoder: decode.Decoder(a)) -> a {
  let assert Ok(read) = decode.run(value, decode.at([name], decoder))
  read
}
