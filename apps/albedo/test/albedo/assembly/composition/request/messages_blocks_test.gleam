//// Both Messages encoders, Claude's and the shared one, over generated
//// histories: Messages refuses an empty text block and a message with no
//// content, so neither may be sent, whatever empty text the transcript or a
//// recorded stream holds; replayed thinking and every image still go out;
//// and the cache marks the ledger records are the breakpoints the body
//// carries.

import albedo_anthropic/request as messages
import albedo_ext_claude/wire
import albedo_http/body as request_body
import albedo_model as types
import albedo_openai
import albedo_property
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck

const model = "claude-fixture"

const detail = "fixture.blocks"

type Step {
  Say(text: String)
  Answer(text: String)
  Show(text: String, images: Int)
  /// A replayed tool call, its stream's recorded blocks, and its result.
  Call(
    text: String,
    thinking: Bool,
    redacted: Bool,
    recorded_empty: Bool,
    output: String,
    images: Int,
  )
}

type Case {
  Case(request: types.Request, steps: List(Step))
}

/// One block as a body carries it, with the blocks a tool result holds.
type Block {
  Block(kind: String, text: String, cache: Option(Int), inner: List(Block))
}

/// The cache marks on a body's tools, its system blocks, and the content of
/// each message.
type Body {
  Body(
    tools: List(Option(Int)),
    system: List(Block),
    messages: List(List(Block)),
  )
}

pub fn messages_bodies_carry_no_empty_text_test() -> Nil {
  use sample <- albedo_property.run(300, case_generator())
  let request = sample.request
  let shared =
    messages.fields(
      request,
      case request.options.cache {
        True -> Some(3600)
        False -> None
      },
      Some(detail),
    )
  let assert Ok(fields) = shared
  check(
    sample,
    json.to_string(json.object(fields)),
    messages.cache_marks(request, 3600),
  )
  use auth <- list.each([
    wire.ApiKey("sk-ant-test"),
    wire.ApiKey("sk-ant-usr-test"),
    wire.Subscription(
      "token",
      "11111111-2222-4333-8444-555555555555",
      "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
    ),
  ])
  let assert Ok(albedo_openai.Exchange(body:, ..)) =
    wire.encode("/nonexistent", auth, request)
  let assert Ok(bytes) = request_body.materialize(body)
  let assert Ok(text) = bit_array.to_string(bytes)
  check(sample, text, wire.cache_marks(auth, request))
}

fn check(sample: Case, body: String, declared: List(types.CacheMark)) -> Nil {
  let assert Ok(body) = json.parse(body, body_decoder())
  let blocks =
    list.flat_map([body.system, ..body.messages], fn(blocks) {
      list.flat_map(blocks, fn(block) { [block, ..block.inner] })
    })
  assert !list.any(blocks, fn(block) {
    block.kind == "text" && block.text == ""
  })
  assert !list.contains(body.messages, [])
  let steps = sample.steps
  assert count(blocks, "thinking")
    == tally(steps, fn(step) {
      case step {
        Call(thinking: True, ..) -> 1
        _ -> 0
      }
    })
  assert count(blocks, "redacted_thinking")
    == tally(steps, fn(step) {
      case step {
        Call(redacted: True, ..) -> 1
        _ -> 0
      }
    })
  assert count(blocks, "image")
    == tally(steps, fn(step) {
      case step {
        Show(images:, ..) | Call(images:, ..) -> images
        _ -> 0
      }
    })
  assert list.map(declared, fn(mark) { #(mark.through, mark.ttl_seconds) })
    == markers(body, list.length(sample.request.input))
}

fn count(blocks: List(Block), kind: String) -> Int {
  list.count(blocks, fn(block) { block.kind == kind })
}

/// The breakpoints a body carries, named as the ledger names them. A mark
/// anywhere but the system prompt or the last block sent matches no span.
fn markers(body: Body, inputs: Int) -> List(#(types.CacheSpan, Int)) {
  let tools =
    option.values(body.tools) |> list.map(fn(ttl) { #(types.ToolsSpan, ttl) })
  let system = option.values(list.map(body.system, fn(block) { block.cache }))
  let system = case system {
    [shared, whole] -> [
      #(types.SharedSystemSpan, shared),
      #(types.SystemSpan, whole),
    ]
    others -> list.map(others, fn(ttl) { #(types.SystemSpan, ttl) })
  }
  let sent = list.flatten(body.messages)
  let last = list.length(sent) - 1
  let input =
    list.index_map(sent, fn(block, at) {
      case block.cache, at == last {
        Some(ttl), True -> [#(types.InputSpan(inputs - 1), ttl)]
        Some(ttl), False -> [#(types.InputSpan(-1), ttl)]
        None, _ -> []
      }
    })
    |> list.flatten
  list.flatten([tools, system, input])
}

fn body_decoder() -> decode.Decoder(Body) {
  use tools <- decode.optional_field("tools", [], decode.list(cache_decoder()))
  use system <- decode.optional_field(
    "system",
    [],
    decode.one_of(decode.list(block_decoder()), [
      decode.string |> decode.map(fn(_) { [] }),
    ]),
  )
  use messages <- decode.field(
    "messages",
    decode.list(decode.at(["content"], decode.list(block_decoder()))),
  )
  decode.success(Body(tools, system, messages))
}

fn block_decoder() -> decode.Decoder(Block) {
  use <- decode.recursive
  use kind <- decode.optional_field("type", "", decode.string)
  use text <- decode.optional_field("text", "-", decode.string)
  use cache <- decode.then(cache_decoder())
  use inner <- decode.optional_field(
    "content",
    [],
    decode.one_of(decode.list(block_decoder()), [
      decode.string |> decode.map(fn(_) { [] }),
    ]),
  )
  decode.success(Block(kind, text, cache, inner))
}

fn cache_decoder() -> decode.Decoder(Option(Int)) {
  let ttl = {
    use ttl <- decode.optional_field("ttl", "5m", decode.string)
    decode.success(case ttl {
      "1h" -> 3600
      _ -> 300
    })
  }
  decode.optional_field(
    "cache_control",
    None,
    decode.optional(ttl),
    decode.success,
  )
}

fn case_generator() -> qcheck.Generator(Case) {
  use steps <- qcheck.bind(qcheck.generic_list(step(), qcheck.bounded_int(0, 6)))
  use instructions <- qcheck.bind(
    pick([None, Some(""), Some("be brief"), Some("shared start\n\nthe rest")]),
  )
  use cache <- qcheck.bind(qcheck.bool())
  use tools <- qcheck.map(qcheck.bool())
  Case(
    types.Request(
      model,
      instructions,
      history(steps),
      case tools {
        True -> [types.Tool("read", "read", json.object([]), False)]
        False -> []
      },
      Some(100),
      types.Options(..types.defaults, cache:, shared_instructions: 12),
    ),
    steps,
  )
}

fn step() -> qcheck.Generator(Step) {
  let text = pick(["", "", "words"])
  let images = qcheck.bounded_int(0, 2)
  qcheck.from_generators(qcheck.map(text, Say), [
    qcheck.map(text, Answer),
    qcheck.map2(text, images, Show),
    {
      use said <- qcheck.bind(text)
      use thinking <- qcheck.bind(qcheck.bool())
      use redacted <- qcheck.bind(qcheck.bool())
      use recorded_empty <- qcheck.bind(qcheck.bool())
      use output <- qcheck.bind(text)
      use images <- qcheck.map(images)
      Call(said, thinking, redacted, recorded_empty, output, images)
    },
  ])
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

/// The inputs `steps` make, each call with an id of its own.
fn history(steps: List(Step)) -> List(types.Input) {
  list.index_map(steps, fn(step, at) {
    case step {
      Say(text) -> [types.User(text)]
      Answer(text) -> [types.Assistant(text)]
      Show(text, count) -> [types.UserImage(text, pictures(count))]
      Call(said, thinking, redacted, recorded_empty, output, count) -> {
        let id = "call-" <> int.to_string(at)
        [
          replay(id, said, thinking, redacted, recorded_empty),
          types.ToolOutput(id, output, pictures(count)),
        ]
      }
    }
  })
  |> list.flatten
}

/// How many of `steps` hold what `has` counts.
fn tally(steps: List(Step), has: fn(Step) -> Int) -> Int {
  list.fold(steps, 0, fn(sum, step) { sum + has(step) })
}

fn pictures(count: Int) -> List(types.Image) {
  let assert Ok(image) = types.image("image/png", "iVBORw0KGgo=", 2, 2, 8)
  list.repeat(image, count)
}

/// A saved tool-call turn whose stream recorded native blocks for both
/// encoders, as each names the tool.
fn replay(
  id: String,
  text: String,
  thinking: Bool,
  redacted: Bool,
  recorded_empty: Bool,
) -> types.Input {
  let blocks = fn(name) {
    list.flatten([
      case thinking {
        True -> [
          json.object([
            #("type", json.string("thinking")),
            #("thinking", json.string("plan")),
            #("signature", json.string("signed")),
          ]),
        ]
        False -> []
      },
      case redacted {
        True -> [
          json.object([
            #("type", json.string("redacted_thinking")),
            #("data", json.string("opaque")),
          ]),
        ]
        False -> []
      },
      case recorded_empty {
        True -> [text_value("")]
        False -> []
      },
      case text {
        "" -> []
        _ -> [text_value(text)]
      },
      [
        json.object([
          #("type", json.string("tool_use")),
          #("id", json.string(id)),
          #("name", json.string(name)),
          #("input", json.object([])),
        ]),
      ],
    ])
  }
  let recorded = fn(tag, name) {
    json.object([
      #("type", json.string(tag)),
      #("model", json.string(model)),
      #("blocks", json.preprocessed_array(blocks(name))),
    ])
  }
  let saved =
    json.object([
      #("role", json.string("assistant")),
      #("content", json.string(text)),
      #(
        "tool_calls",
        json.preprocessed_array([
          json.object([
            #("id", json.string(id)),
            #("type", json.string("function")),
            #(
              "function",
              json.object([
                #("name", json.string("read")),
                #("arguments", json.string("{}")),
              ]),
            ),
          ]),
        ]),
      ),
      #(
        "reasoning_details",
        json.preprocessed_array([
          recorded("claude.blocks", wire.claude_name("read")),
          recorded(detail, "read"),
        ]),
      ),
    ])
  let assert Ok(item) =
    json.parse(
      json.to_string(saved),
      types.replay_decoder(types.ChatCompletions),
    )
  types.Replay(item)
}

fn text_value(text: String) -> Json {
  json.object([#("type", json.string("text")), #("text", json.string(text))])
}
