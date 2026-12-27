//// The messages a kernel's link carries (`albedo_link.py`), one JSON object
//// per 4-byte-framed packet. After the attach handshake every frame either
//// way is wrapped as `{"seq", "ack", "frame"}`: `seq` numbers it for resend
//// after a reattach, and `ack` is the highest sequence the sender has seen
//// from the other side. Acks, pings, the hello, the bridge's bundle and a
//// refusal travel unwrapped. The driver owns the sequence state.
////
//// a zero first byte marks a binary packet, since json text never starts with one.
////
//// `encode` writes every frame the daemon sends a kernel. The kernel reads
//// them with `albedo_protocol.parse_incoming`, and `test/contract` checks the
//// two sides against each other.
////
//// Generated sections come from `python/runtime/wire/albedo_protocol.py`.
//// Run `python3 test/checks/generate.py kernel` instead of editing them.

import albedo/kernel/protocol/frame as kernel_frame
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

/// A frame the daemon sends a kernel, before its sequence envelope.
///
/// `Execute` runs a cell. `Snapshot` saves the namespace to `path`. `Restore`
/// revives it with the archive at `originals` when the kernel can read it.
///
/// `Event` is unsolicited. No answer frame comes back: a handler that must
/// report something does so with an ordinary host call, whose reply ledger
/// makes it exactly-once. The outbox persists the event like any other frame,
/// so a reattach resends it and sequence dedup drops the repeat. `payload`
/// stays typed until this encoder.
pub type Outgoing {
  // BEGIN GENERATED requests
  Execute(
    id: String,
    code: String,
    turn: Option(String),
    durable: Bool,
    max_edge: Int,
    text_only: Bool,
    media: List(String),
    max_fps: Option(Float),
    clip_room: Int,
    max_clip_bytes: Int,
    snapshots: Bool,
    cell_metrics: Bool,
    timeout_ms: Int,
  )
  Shutdown
  JobStop(id: String)
  Event(id: String, name: String, payload: json.Json)
  Snapshot(id: String, path: String)
  Restore(id: String, path: String, originals: Option(String))
  // END GENERATED requests
  /// The answer to the kernel's host call `id`: `value` is the host's reply,
  /// already encoded as `{"ok": true, "value": ...}` or
  /// `{"ok": false, "code": ..., "message": ...}`.
  Reply(id: String, value: String)
  Interrupt(id: String, reason: InterruptReason)
  /// Ask the kernel something it answers with a frame of the same type.
  Ask(id: String, question: Question)
}

/// Why the daemon interrupts a cell.
pub type InterruptReason {
  Deadline
  Cancelled
}

/// What an `Ask` asks. `JobRead` requests one page of output, the last page
/// when `offset` is None. `CellClaim` requests a cell's result after a restart.
pub type Question {
  // BEGIN GENERATED questions
  HookScope(epoch: Int, names: Option(List(String)))
  JobList
  JobRead(job: String, offset: Option(Int), limit: Int)
  CellClaim(cell: String)
  // END GENERATED questions
}

/// The kind of answer a question gets back.
fn question_kind(question: Question) -> kernel_frame.AskKind {
  case question {
    HookScope(..) -> kernel_frame.HookScope
    JobList -> kernel_frame.JobList
    JobRead(..) -> kernel_frame.JobRead
    CellClaim(..) -> kernel_frame.CellClaim
  }
}

/// `frame` as the JSON text the envelope carries.
pub fn encode(frame: Outgoing) -> String {
  case frame {
    // BEGIN GENERATED encode requests
    Execute(..) ->
      typed("execute", frame.id, [
        #("code", json.string(frame.code)),
        #("turn", json.nullable(frame.turn, json.string)),
        #("durable", json.bool(frame.durable)),
        #("max_edge", json.int(frame.max_edge)),
        #("text_only", json.bool(frame.text_only)),
        #("media", json.array(frame.media, json.string)),
        #("max_fps", json.nullable(frame.max_fps, json.float)),
        #("clip_room", json.int(frame.clip_room)),
        #("max_clip_bytes", json.int(frame.max_clip_bytes)),
        #("snapshots", json.bool(frame.snapshots)),
        #("timeout_ms", json.int(frame.timeout_ms)),
        ..case frame.cell_metrics {
          True -> [#("cell_metrics_v1", json.bool(True))]
          False -> []
        }
      ])
    Shutdown ->
      json.object([#("type", json.string("shutdown"))]) |> json.to_string
    JobStop(..) -> typed("job_stop", frame.id, [])
    Event(..) ->
      typed("event", frame.id, [
        #("name", json.string(frame.name)),
        #("payload", frame.payload),
      ])
    Snapshot(..) ->
      typed("snapshot", frame.id, [#("path", json.string(frame.path))])
    Restore(..) ->
      typed(
        "restore",
        frame.id,
        option.values([
          Some(#("path", json.string(frame.path))),
          option.map(frame.originals, fn(v) { #("originals", json.string(v)) }),
        ]),
      )
    // END GENERATED encode requests
    Reply(id:, value:) -> reply(id, value)
    Interrupt(id:, reason:) ->
      typed("interrupt", id, [
        #("reason", json.string(interrupt_reason(reason))),
      ])
    Ask(id:, question:) ->
      typed(
        kernel_frame.ask_name(question_kind(question)),
        id,
        ask_fields(question),
      )
  }
}

fn interrupt_reason(reason: InterruptReason) -> String {
  case reason {
    Deadline -> "deadline"
    Cancelled -> "cancelled"
  }
}

fn ask_fields(question: Question) -> List(#(String, json.Json)) {
  case question {
    // BEGIN GENERATED encode questions
    HookScope(..) -> [
      #("epoch", json.int(question.epoch)),
      #("names", json.nullable(question.names, json.array(_, json.string))),
    ]
    JobList -> []
    JobRead(..) ->
      option.values([
        option.map(question.offset, fn(v) { #("offset", json.int(v)) }),
        Some(#("job", json.string(question.job))),
        Some(#("limit", json.int(question.limit))),
      ])
    CellClaim(..) -> [#("cell", json.string(question.cell))]
    // END GENERATED encode questions
  }
}

fn typed(
  kind: String,
  id: String,
  fields: List(#(String, json.Json)),
) -> String {
  json.object([#("type", json.string(kind)), #("id", json.string(id)), ..fields])
  |> json.to_string
}

/// One message from the kernel or its bridge.
pub type Incoming {
  /// A sequenced kernel frame, a JSON object, with the kernel's ack when it
  /// sent a whole number.
  Framed(seq: Int, ack: Option(Int), frame: Dynamic)
  /// An ack alone, when it is a whole number.
  Acked(ack: Option(Int))
  /// The answer to the liveness ping numbered `seq`.
  Pong(seq: Int)
  /// The kernel's hello after an attach, a JSON object.
  Hello(hello: Dynamic)
  /// The bundle digest a bridge announces for the tree it starts from.
  BridgeBundle(bundle: Dynamic)
  /// The kernel refused the attach.
  Refused(reason: Dynamic)
  Invalid
}

pub fn decode(data: BitArray) -> Incoming {
  case data {
    <<0, size:size(32), envelope:bytes-size(size), payload:bytes>> ->
      case parse(envelope) {
        Framed(seq, ack, frame) ->
          Framed(
            seq,
            ack,
            maps_put(dynamic.string("data"), dynamic.bit_array(payload), frame),
          )
        _ -> Invalid
      }
    _ -> parse(data)
  }
}

fn parse(data: BitArray) -> Incoming {
  // `json:decode` raises on malformed input, and a malformed packet must not
  // crash the driver.
  case albedo_protect.attempt(fn() { json.parse_bits(data, decode.dynamic) }) {
    Ok(Ok(message)) -> classify(message)
    _ -> Invalid
  }
}

fn classify(message: Dynamic) -> Incoming {
  let framed = {
    use seq <- decode.field("seq", decode.int)
    use frame <- decode.field("frame", object())
    use ack <- decode.then(ack())
    decode.success(Framed(seq, ack, frame))
  }
  let acked = {
    use _ <- decode.field("ack", decode.dynamic)
    use ack <- decode.then(ack())
    decode.success(Acked(ack))
  }
  let pong =
    decode.field("pong", decode.int, fn(seq) { decode.success(Pong(seq)) })
  let hello =
    decode.field("hello", object(), fn(hello) { decode.success(Hello(hello)) })
  let bridge =
    decode.subfield(["bridge", "bundle"], decode.dynamic, fn(bundle) {
      decode.success(BridgeBundle(bundle))
    })
  let refused =
    decode.field("refused", decode.dynamic, fn(reason) {
      decode.success(Refused(reason))
    })
  decode.run(
    message,
    decode.one_of(framed, [acked, pong, hello, bridge, refused]),
  )
  |> result.unwrap(Invalid)
}

/// A decoded message's `ack` when it is a whole number, as a hello carries.
pub fn ack_of(message: Dynamic) -> Option(Int) {
  decode.run(message, ack()) |> result.unwrap(None)
}

/// The `ack` field when it is a whole number.
fn ack() -> decode.Decoder(Option(Int)) {
  decode.optional_field(
    "ack",
    None,
    decode.one_of(decode.map(decode.int, Some), [decode.success(None)]),
    decode.success,
  )
}

fn object() -> decode.Decoder(Dynamic) {
  decode.new_primitive_decoder("Object", fn(value) {
    case is_map(value) {
      True -> Ok(value)
      False -> Error(value)
    }
  })
}

/// A sequenced frame, `frame` already encoded. The frame is not copied.
pub fn envelope(seq: Int, ack: Int, frame: String) -> StringTree {
  string_tree.from_strings([
    "{\"seq\":",
    int.to_string(seq),
    ",\"ack\":",
    int.to_string(ack),
    ",\"frame\":",
    frame,
    "}",
  ])
}

/// The deepest a host reply's arrays and objects may nest. Python's
/// `json.loads` recurses once per level and raises near 1000 (992 in a 3.11
/// reader thread); the link reader refuses such a frame and detaches, and the
/// unacknowledged reply would come back on every reattach. 512 leaves room for
/// the frame's own two levels and the reader's stack, and stays far above
/// what `albedo_values` writes, which caps a value at 32 levels.
pub const max_reply_depth = 512

/// The frame answering host call `id` with `value`, the host's reply as JSON
/// text. The reply is spliced in as it came, not decoded and encoded again.
/// A reply nested deeper than `max_reply_depth` is replaced by a failed one,
/// so the kernel's call raises and its link stays up.
pub fn reply(id: String, value: String) -> String {
  let value = case nesting_depth(value) > max_reply_depth {
    True ->
      failed_reply(
        "too_deep",
        "the host reply nests deeper than "
          <> int.to_string(max_reply_depth)
          <> " levels, more than a kernel reads",
      )
    False -> value
  }
  "{\"type\":\"reply\",\"id\":"
  <> json.to_string(json.string(id))
  <> ",\"value\":"
  <> value
  <> "}"
}

/// A failed host reply, as `sdk/rpc.reply` writes one. The kernel modules sit
/// below the SDK, so they cannot call that.
pub fn failed_reply(code: String, message: String) -> String {
  json.object([
    #("ok", json.bool(False)),
    #("code", json.string(code)),
    #("message", json.string(message)),
  ])
  |> json.to_string
}

/// How deeply `text`'s arrays and objects nest, counting brackets outside
/// string literals. One linear pass over the bytes; it does not validate the
/// JSON.
pub fn nesting_depth(text: String) -> Int {
  scan_depth(<<text:utf8>>, 0, 0)
}

fn scan_depth(data: BitArray, depth: Int, deepest: Int) -> Int {
  case data {
    <<"\"":utf8, rest:bytes>> -> scan_depth(skip_string(rest), depth, deepest)
    <<"[":utf8, rest:bytes>> | <<"{":utf8, rest:bytes>> ->
      scan_depth(rest, depth + 1, int.max(deepest, depth + 1))
    <<"]":utf8, rest:bytes>> | <<"}":utf8, rest:bytes>> ->
      scan_depth(rest, depth - 1, deepest)
    <<_, rest:bytes>> -> scan_depth(rest, depth, deepest)
    _ -> deepest
  }
}

/// The bytes after the string literal `data` starts inside.
fn skip_string(data: BitArray) -> BitArray {
  case data {
    <<"\\":utf8, _, rest:bytes>> -> skip_string(rest)
    <<"\"":utf8, rest:bytes>> -> rest
    <<_, rest:bytes>> -> skip_string(rest)
    _ -> <<>>
  }
}

/// An ack of everything up to `seq`.
pub fn ack_frame(seq: Int) -> String {
  json.object([#("ack", json.int(seq))]) |> json.to_string
}

/// A liveness ping. Pings are neither sequenced nor persisted: a probe means
/// nothing after a reattach.
pub fn ping(seq: Int) -> String {
  json.object([#("ping", json.int(seq))]) |> json.to_string
}

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "maps", "put")
fn maps_put(key: Dynamic, value: Dynamic, map: Dynamic) -> Dynamic
