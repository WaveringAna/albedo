//// The event socket's command parser (`http/event_command`) against the
//// protocol in docs/openapi.yaml `getEvents`: four command shapes, keys of 1
//// to 128 bytes, commands of at most 4096 bytes, and a refused command
//// reported under its key when it has a usable one and an empty key
//// otherwise.
////
//// The defects are a valid command refused or misread, a malformed one
//// accepted (an unknown field, a duplicate field, a bad key), a crash on
//// arbitrary client text, and an error frame that echoes an oversized key.
//// The parser is pure, so generated frames replace the end-to-end cases that
//// sent a few of them over a socket.

import albedo/http/events/event_command.{
  CollectionTarget, Ping, SessionTarget, Stop, Subscribe,
}
import albedo_property
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import qcheck.{type Generator}

/// One field of a command frame, already encoded.
type Field =
  #(String, json.Json)

/// A valid frame's fields and the command it must parse to.
type Valid {
  Valid(fields: List(Field), command: event_command.Command)
}

fn key() -> Generator(String) {
  qcheck.from_generators(qcheck.constant("k"), [
    qcheck.constant("é"),
    qcheck.constant(string.repeat("x", 128)),
    // 64 two-byte characters: 128 bytes.
    qcheck.constant(string.repeat("é", 64)),
    qcheck.non_empty_string_from(qcheck.printable_ascii_codepoint())
      |> qcheck.map(string.slice(_, 0, 40)),
  ])
}

/// A count sent as a JSON integer.
fn count(name: String) -> Generator(Option(#(Field, #(String, String)))) {
  qcheck.option_from(
    qcheck.map(qcheck.bounded_int(0, 300), fn(n) {
      #(#(name, json.int(n)), #(name, int.to_string(n)))
    }),
  )
}

/// A replay generation, which is a string.
fn generation() -> Generator(Option(#(Field, #(String, String)))) {
  qcheck.option_from(
    qcheck.map(qcheck.string(), fn(text) {
      #(#("after_generation", json.string(text)), #("after_generation", text))
    }),
  )
}

fn valid() -> Generator(Valid) {
  qcheck.from_generators(
    qcheck.constant(Valid([#("type", json.string("ping"))], Ping)),
    [
      qcheck.map(key(), fn(key) {
        Valid(
          [#("type", json.string("stop")), #("key", json.string(key))],
          Stop(key),
        )
      }),
      qcheck.map(key(), fn(key) {
        Valid(
          [#("type", json.string("sessions")), #("key", json.string(key))],
          Subscribe(key, CollectionTarget, []),
        )
      }),
      qcheck.map5(
        key(),
        qcheck.string(),
        count("tail"),
        generation(),
        count("after_seq"),
        fn(key, id, tail, generation, sequence) {
          let optional = option.values([tail, generation, sequence])
          Valid(
            list.append(
              [
                #("type", json.string("session")),
                #("key", json.string(key)),
                #("session_id", json.string(id)),
              ],
              list.map(optional, fn(pair) { pair.0 }),
            ),
            Subscribe(
              key,
              SessionTarget(id),
              list.map(optional, fn(pair) { pair.1 }),
            ),
          )
        },
      ),
    ],
  )
}

/// The frame's fields in some order: the parser must not care.
fn encode(fields: List(Field), rotation: Int) -> String {
  let n = list.length(fields)
  let rotation = case n {
    0 -> 0
    _ -> rotation % n
  }
  let #(front, back) = list.split(fields, rotation)
  json.object(list.append(back, front)) |> json.to_string
}

pub fn every_valid_command_parses_to_itself_test() -> Nil {
  use #(valid, rotation) <- albedo_property.run(
    300,
    qcheck.tuple2(valid(), qcheck.bounded_int(0, 5)),
  )
  assert event_command.parse(encode(valid.fields, rotation))
    == Ok(valid.command)
}

/// One way to break a valid frame.
type Break {
  ExtraField
  UnknownType
  EmptyKey
  LongKey
  DuplicateField
  DropType
  WrongKeyType
}

fn break() -> Generator(Break) {
  qcheck.from_generators(qcheck.constant(ExtraField), [
    qcheck.constant(UnknownType),
    qcheck.constant(EmptyKey),
    qcheck.constant(LongKey),
    qcheck.constant(DuplicateField),
    qcheck.constant(DropType),
    qcheck.constant(WrongKeyType),
  ])
}

fn replace(fields: List(Field), name: String, value: json.Json) -> List(Field) {
  case list.key_find(fields, name) {
    Ok(_) -> list.key_set(fields, name, value)
    Error(Nil) -> fields
  }
}

pub fn a_broken_command_is_refused_under_a_bounded_key_test() -> Nil {
  use #(valid, broken) <- albedo_property.run(
    300,
    qcheck.tuple2(valid(), break()),
  )
  let has_key = list.key_find(valid.fields, "key") |> option.from_result
  let text = case broken {
    ExtraField -> encode([#("unexpected", json.bool(True)), ..valid.fields], 0)
    UnknownType ->
      encode(replace(valid.fields, "type", json.string("subscribe")), 0)
    EmptyKey -> encode(list.key_set(valid.fields, "key", json.string("")), 0)
    LongKey ->
      encode(
        list.key_set(valid.fields, "key", json.string(string.repeat("é", 65))),
        0,
      )
    DuplicateField -> {
      let text = encode(valid.fields, 0)
      string.drop_end(text, 1) <> ",\"type\":\"ping\"}"
    }
    DropType ->
      encode(list.filter(valid.fields, fn(field) { field.0 != "type" }), 0)
    WrongKeyType -> encode(list.key_set(valid.fields, "key", json.int(1)), 0)
  }
  // Breaking the key of a ping adds a field a ping does not take.
  let assert Error(_) = event_command.parse(text)
  let reported = event_command.error_key(text)
  assert string.code_unit_size(reported) <= 128
  case broken, has_key {
    // A key that is still a short string is reported, so the client can tell
    // which follow failed.
    ExtraField, Some(_) | UnknownType, Some(_) | DropType, Some(_) -> {
      assert Ok(json.to_string(json.string(reported)))
        == list.key_find(valid.fields, "key") |> result_map(json.to_string)
    }
    LongKey, _ | WrongKeyType, _ -> {
      assert reported == ""
    }
    _, _ -> Nil
  }
}

fn result_map(result: Result(a, Nil), f: fn(a) -> b) -> Result(b, Nil) {
  case result {
    Ok(value) -> Ok(f(value))
    Error(Nil) -> Error(Nil)
  }
}

/// Arbitrary client text: JSON fragments, raw strings, and sizes around the
/// 4096-byte limit.
fn noise() -> Generator(String) {
  let fragment =
    qcheck.from_generators(qcheck.constant("{"), [
      qcheck.constant("}"),
      qcheck.constant("\"key\":"),
      qcheck.constant("\"type\":\"session\""),
      qcheck.constant(","),
      qcheck.constant("\"\\u0000\""),
      qcheck.constant("\"é\""),
      qcheck.constant("[1,"),
      qcheck.constant("null"),
      qcheck.string(),
    ])
  qcheck.from_generators(qcheck.map(qcheck.list_from(fragment), string.concat), [
    qcheck.map(qcheck.bounded_int(4080, 4100), fn(n) {
      let body = "{\"type\":\"stop\",\"key\":\""
      body <> string.repeat("a", n - string.code_unit_size(body) - 2) <> "\"}"
    }),
    qcheck.map(qcheck.bounded_int(120, 140), fn(n) {
      "{\"type\":\"nope\",\"key\":\"" <> string.repeat("b", n) <> "\"}"
    }),
  ])
}

pub fn arbitrary_text_never_crashes_the_parser_test() -> Nil {
  use text <- albedo_property.run(500, noise())
  let parsed = event_command.parse(text)
  case string.code_unit_size(text) > event_command.command_limit {
    True -> {
      let assert Error(_) = parsed
      Nil
    }
    False -> Nil
  }
  assert string.code_unit_size(event_command.error_key(text)) <= 128
}

/// `tail` and `after_seq` are JSON integers: one sent as its decimal string
/// is refused rather than read.
pub fn a_count_sent_as_text_is_refused_test() -> Nil {
  use #(name, n) <- albedo_property.run(
    50,
    qcheck.tuple2(
      qcheck.from_generators(qcheck.constant("tail"), [
        qcheck.constant("after_seq"),
      ]),
      qcheck.bounded_int(0, 300),
    ),
  )
  let text =
    json.object([
      #("type", json.string("session")),
      #("key", json.string("k")),
      #("session_id", json.string("s")),
      #(name, json.string(int.to_string(n))),
    ])
    |> json.to_string
  let assert Error(_) = event_command.parse(text)
  Nil
}
