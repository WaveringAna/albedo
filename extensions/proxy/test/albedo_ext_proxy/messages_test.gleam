//// Anthropic Messages as a client reads the proxy's answers. A streamed
//// reply must be a well-formed event sequence (each block started once in
//// index order, its deltas between its start and stop, every block stopped
//// before the message ends) from which the client rebuilds the text, the
//// thinking and the calls the provider settled. The defects: a block left
//// open or stopped twice, a delta for a closed or unknown block, a call's
//// arguments lost, doubled or missing what the provider settled at the end,
//// or the saved turn's token on any call but the first. A client takes the
//// size of its conversation from `message_start`, so a start that says 0 when
//// the provider had already counted the input is a defect too.
////
//// Parsing must list every file id a request names, and turn a request that
//// names one the caller could not resolve into a refusal.

import albedo_ext_proxy/chat
import albedo_ext_proxy/messages
import albedo_model as types
import albedo_property
import albedo_wire/proxy as wire
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

const token = "0123456789abcdef0123456789abcdef"

/// One thing the provider streams: text, thinking, or a call's
/// announcement or fragment.
type Step {
  Said(String)
  Thought(String)
  Call(Int)
}

type Planned {
  Planned(announced: Bool, fragments: List(String), settled_tail: String)
}

/// A block as the client accumulates it.
type Block {
  TextBlock(text: String)
  ThinkingBlock(text: String)
  ToolBlock(id: String, name: String, input: String)
}

pub fn a_client_rebuilds_the_settled_turn_from_the_events_test() -> Nil {
  use #(calls, steps) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.generic_list(planned(), qcheck.bounded_int(0, 3)),
      qcheck.generic_list(step(), qcheck.bounded_int(0, 30)),
    ),
  )
  let events = events(calls, steps)
  let turn = settled(calls)
  let #(stream, sent) =
    list.fold(events, #(messages.stream(token), []), fn(acc, event) {
      let #(stream, sent) = acc
      let #(stream, more) = delta(stream, event)
      #(stream, list.append(sent, more))
    })
  let #(stream, closing) = messages.closing(stream, client_reply, turn)
  let sent = list.append(sent, closing)
  assert messages.carries(stream) == { calls != [] }
  let blocks = read(sent)
  let texts = fn(pick) { list.filter_map(blocks, pick) |> string.concat }
  assert texts(fn(block) {
      case block {
        TextBlock(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    == list.filter_map(steps, fn(step) {
      case step {
        Said(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    |> string.concat
  assert texts(fn(block) {
      case block {
        ThinkingBlock(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    == list.filter_map(steps, fn(step) {
      case step {
        Thought(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    |> string.concat
  let tools =
    list.filter_map(blocks, fn(block) {
      case block {
        ToolBlock(id, name, input) -> Ok(#(id, name, input))
        _ -> Error(Nil)
      }
    })
  // Every settled call reaches the client once, with its settled arguments,
  // and only the first the client sees carries the token.
  assert list.sort(list.map(tools, fn(tool) { tool.2 }), string.compare)
    == list.sort(
      list.map(turn.tool_calls, fn(call) { call.arguments }),
      string.compare,
    )
  list.index_map(tools, fn(tool, position) {
    assert string.contains(tool.0, "__albedo__" <> token) == { position == 0 }
  })
  Nil
}

pub fn parsing_lists_the_named_files_and_refuses_unresolved_ones_test() -> Nil {
  use #(ids, missing) <- albedo_property.run(
    200,
    qcheck.tuple2(
      qcheck.generic_list(qcheck.bounded_int(0, 5), qcheck.bounded_int(1, 6)),
      qcheck.bounded_int(0, 5),
    ),
  )
  let name = fn(n) { "file_" <> int.to_string(n) }
  let block = fn(n) {
    json.object([
      #("type", json.string("image")),
      #(
        "source",
        json.object([
          #("type", json.string("file")),
          #("file_id", json.string(name(n))),
        ]),
      ),
    ])
  }
  let body =
    json.object([
      #("model", json.string("held/m")),
      #("max_tokens", json.int(16)),
      #(
        "messages",
        json.preprocessed_array([
          json.object([
            #("role", json.string("user")),
            #(
              "content",
              json.preprocessed_array([
                json.object([
                  #("type", json.string("text")),
                  #("text", json.string("look")),
                ]),
                ..list.map(ids, block)
              ]),
            ),
          ]),
        ]),
      ),
    ])
  let assert Ok(raw) = json.parse(json.to_string(body), decode.dynamic)
  let assert Ok(request) = messages.parse(raw)
  assert messages.files(request) == list.unique(list.map(ids, name))
  let held =
    list.unique(ids)
    |> list.filter(fn(n) { n != missing })
    |> list.map(fn(n) {
      let assert Ok(image) = types.held_image("image/png", name(n), 1, 1, 1)
      #(name(n), image)
    })
    |> dict.from_list
  case list.contains(ids, missing), messages.completion(request, held) {
    True, Error(reason) -> {
      assert string.contains(reason, name(missing))
    }
    False, Ok(completion) -> {
      assert completion.profile == "held"
    }
    _, _ -> panic as "a file id resolved wrongly"
  }
}

/// The events the provider streams for `steps`, with each call's
/// fragments placed where the steps name it, its announcement first.
fn events(calls: List(Planned), steps: List(Step)) -> List(types.Event) {
  let #(_, events) =
    list.fold(steps, #(dict.new(), []), fn(acc, step) {
      let #(used, events) = acc
      case step {
        Said(text) -> #(used, [types.TextDelta(0, 0, text), ..events])
        Thought(text) -> #(used, [types.ThinkingDelta(text), ..events])
        Call(n) ->
          case list.drop(calls, n % int.max(1, list.length(calls))) {
            [] -> acc
            [Planned(announced, fragments, _), ..] -> {
              let index = n % list.length(calls)
              let seen = dict.get(used, index) |> result.unwrap(0)
              let opening = case seen, announced {
                0, True -> [types.CallStarted(index, id(index), "tool")]
                _, _ -> []
              }
              let fragment = case list.drop(fragments, seen) {
                [fragment, ..] -> [
                  types.ArgumentsDelta(index, "tool", fragment),
                ]
                [] -> []
              }
              #(
                dict.insert(used, index, seen + 1),
                list.append(
                  list.reverse(list.append(opening, fragment)),
                  events,
                ),
              )
            }
          }
      }
    })
  list.reverse(events)
}

/// The turn the provider settles: every call with all its fragments and
/// its settled tail, whatever streamed.
fn settled(calls: List(Planned)) -> types.Turn {
  let tool_calls =
    list.index_map(calls, fn(call, index) {
      types.ToolCall(
        id(index),
        "tool",
        string.concat(call.fragments) <> call.settled_tail,
      )
    })
  types.Turn(
    response_id: None,
    output: [],
    tool_calls:,
    usage: None,
    finish: case calls {
      [] -> types.Complete
      _ -> types.ToolCalls
    },
    thought_ms: None,
    call_indices: list.index_map(calls, fn(_, index) { #(id(index), index) }),
    thread: None,
  )
}

fn id(index: Int) -> String {
  "toolu_" <> int.to_string(index)
}

fn planned() -> Generator(Planned) {
  qcheck.map3(
    qcheck.bool(),
    qcheck.generic_list(fragment(), qcheck.bounded_int(0, 4)),
    qcheck.from_generators(qcheck.return(""), [qcheck.return("}")]),
    Planned,
  )
}

fn step() -> Generator(Step) {
  qcheck.from_generators(fragment() |> qcheck.map(Said), [
    fragment() |> qcheck.map(Thought),
    qcheck.bounded_int(0, 2) |> qcheck.map(Call),
    qcheck.bounded_int(0, 2) |> qcheck.map(Call),
  ])
}

fn fragment() -> Generator(String) {
  qcheck.non_empty_string_from(qcheck.lowercase_ascii_codepoint())
}

pub fn the_start_says_what_the_upstream_metered_first_test() -> Nil {
  let metered = types.Usage(226, 1, Some(200), Some(14), None, None, None)
  // The provider's headers are not its answer yet.
  let assert #(stream, []) = delta(messages.stream(token), types.Responded(200))
  let assert #(stream, []) = delta(stream, types.Metered(metered, None))
  let assert #(stream, [start]) = delta(stream, types.Started("msg_far"))
  assert start_usage(start) == #(12, 200, 14)
  let assert #(_, []) = delta(stream, types.Metered(metered, None))
  Nil
}

pub fn a_start_waits_no_longer_than_the_upstream_test() -> Nil {
  use event <- list.each([types.Started("resp_1"), types.TextDelta(0, 0, "hi")])
  let assert #(_, [start, ..]) = delta(messages.stream(token), event)
  assert start_usage(start) == #(0, 0, 0)
}

/// A provider that says nothing until its reply is whole has counted it.
pub fn a_reply_with_no_events_starts_with_its_own_usage_test() -> Nil {
  let turn =
    types.Turn(
      ..settled([]),
      usage: Some(types.Usage(7, 2, None, None, None, None, None)),
    )
  let assert #(_, [start, ..]) =
    messages.closing(messages.stream(token), client_reply, turn)
  assert start_usage(start) == #(7, 0, 0)
}

pub fn a_failed_stream_still_starts_once_test() -> Nil {
  let names = fn(stream) {
    messages.failed(stream, client_reply, "down")
    |> list.map(wire.get_proxy_message_event_tag)
  }
  let fresh = messages.stream(token)
  assert names(fresh) == ["message_start", "error"]
  assert names(delta(fresh, types.Started("msg_far")).0) == ["error"]
}

const client_reply = chat.Reply("msg_1", 0, "p/m")

fn delta(
  stream: messages.Stream,
  event: types.Event,
) -> #(messages.Stream, List(messages.Event)) {
  messages.delta(stream, client_reply, event)
}

/// The start's input, cache read and cache write tokens.
fn start_usage(event: messages.Event) -> #(Int, Int, Int) {
  assert wire.get_proxy_message_event_tag(event) == "message_start"
  let tokens = fn(name) {
    field(
      json.to_string(wire.encode_proxy_message_event(event)),
      decode.at(["message", "usage", name], decode.int),
    )
  }
  #(
    tokens("input_tokens"),
    tokens("cache_read_input_tokens"),
    tokens("cache_creation_input_tokens"),
  )
}

/// The blocks a client holds after `events`, checking the sequence rules
/// as it reads.
fn read(events: List(messages.Event)) -> List(Block) {
  let assert [first, ..] = events
  assert wire.get_proxy_message_event_tag(first) == "message_start"
  let assert Ok(last) = list.last(events)
  assert wire.get_proxy_message_event_tag(last) == "message_stop"
  let #(blocks, open, ended) =
    list.fold(events, #(dict.new(), [], False), fn(acc, event) {
      let #(blocks, open, ended) = acc
      assert !ended
      let data = json.to_string(wire.encode_proxy_message_event(event))
      case wire.get_proxy_message_event_tag(event) {
        "content_block_start" -> {
          let index = field(data, decode.at(["index"], decode.int))
          assert index == dict.size(blocks)
          let block =
            field(
              data,
              decode.at(["content_block"], {
                use kind <- decode.field("type", decode.string)
                case kind {
                  "text" -> decode.success(TextBlock(""))
                  "thinking" -> decode.success(ThinkingBlock(""))
                  _ -> {
                    use id <- decode.field("id", decode.string)
                    use name <- decode.field("name", decode.string)
                    decode.success(ToolBlock(id, name, ""))
                  }
                }
              }),
            )
          #(dict.insert(blocks, index, block), [index, ..open], False)
        }
        "content_block_delta" -> {
          let index = field(data, decode.at(["index"], decode.int))
          assert list.contains(open, index)
          let assert Ok(block) = dict.get(blocks, index)
          let block = case block {
            TextBlock(text) ->
              TextBlock(
                text <> field(data, decode.at(["delta", "text"], decode.string)),
              )
            ThinkingBlock(text) ->
              ThinkingBlock(
                text
                <> field(data, decode.at(["delta", "thinking"], decode.string)),
              )
            ToolBlock(id, name, input) ->
              ToolBlock(
                id,
                name,
                input
                  <> field(
                  data,
                  decode.at(["delta", "partial_json"], decode.string),
                ),
              )
          }
          #(dict.insert(blocks, index, block), open, False)
        }
        "content_block_stop" -> {
          let index = field(data, decode.at(["index"], decode.int))
          assert list.contains(open, index)
          #(blocks, list.filter(open, fn(open) { open != index }), False)
        }
        "message_delta" -> {
          assert open == []
          #(blocks, open, False)
        }
        "message_stop" -> #(blocks, open, True)
        _ -> #(blocks, open, False)
      }
    })
  assert open == []
  assert ended
  ordered(blocks)
}

fn field(data: String, decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = json.parse(data, decoder)
  value
}

fn ordered(blocks: Dict(Int, Block)) -> List(Block) {
  dict.to_list(blocks)
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  |> list.map(fn(pair) { pair.1 })
}

/// The wire schema leaves messages open and has no token ceiling.
pub fn message_fields_and_token_limits_remain_strict_test() -> Nil {
  let assert Ok(extra) =
    json.parse(
      "{\"model\":\"p\",\"messages\":[{\"role\":\"user\",\"content\":\"ok\",\"name\":\"extra\"}]}",
      decode.dynamic,
    )
  let assert Error(_) = messages.parse(extra)
  let assert Ok(large) =
    json.parse(
      "{\"model\":\"p\",\"messages\":[],\"max_tokens\":9007199254740992}",
      decode.dynamic,
    )
  let assert Error(_) = messages.parse(large)
  Nil
}

pub fn tool_choice_and_effort_reach_the_provider_test() -> Nil {
  let assert Ok(raw) =
    json.parse(
      "{
      \"model\":\"p\",\"messages\":[],
      \"system\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}],
      \"tools\":[{\"name\":\"ls\",\"input_schema\":{},\"strict\":true}],
      \"tool_choice\":{\"type\":\"tool\",\"name\":\"ls\",\"disable_parallel_tool_use\":true},
      \"thinking\":{\"type\":\"adaptive\"},\"output_config\":{\"effort\":\"low\"}
    }",
      decode.dynamic,
    )
  let assert Ok(parsed) = messages.parse(raw)
  let assert Ok(completion) = messages.completion(parsed, dict.new())
  let request = completion.request
  assert request.instructions == Some("a\n\nb")
  let assert [types.Tool("ls", _, _, True)] = request.tools
  assert request.options.tool_choice == Some(types.NamedTool("ls"))
  assert request.options.parallel_tool_calls == Some(False)
  assert request.options.effort == Some(types.Low)
}
