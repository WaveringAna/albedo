//// The kernel link's frames, the daemon's side of the contract.
////
//// A frame the kernel refuses kills it (`albedo_cells.dispatch` dies on a
//// frame `parse_incoming` rejects), and a frame the daemon misreads is
//// dropped. The two sides use different languages and JSON libraries, so
//// only running both catches a disagreement. The properties here send the
//// daemon's frames, `wire.encode` inside `wire.envelope`, through the
//// kernel's reader in `test/contract/kernel_frames.py` and read its echo
//// back with `wire.decode`. `test/contract/kernel_frames_test.py` drives the
//// other direction through `ops`.

import albedo/contract/peer.{type Peer}
import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/frame as kernel_frame
import albedo/kernel/protocol/wire
import albedo_json
import albedo_property
import albedo_protect
import albedo_sdk/rpc
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/string_tree
import qcheck.{type Generator}

pub const contract = "kernel_frames"

/// The kernel reads at most this many bytes in one frame (`albedo_link.MAX_FRAME`).
const max_frame = 8_388_608

// The daemon reading the kernel's packets.

/// The daemon's side of the kernel's packets, for the Python-driven property.
pub fn ops() -> List(peer.Op) {
  [peer.Op(contract:, op: "kernel_packets", run: kernel_packets)]
}

fn kernel_packets(cases: List(Dynamic)) -> List(Json) {
  use case_ <- list.map(cases)
  let packet =
    decode.run(case_, decode.at(["packet"], decode.string))
    |> result_then(bit_array.base64_decode)
  case packet {
    Ok(bytes) ->
      case albedo_protect.rescue(fn() { read_kernel_packet(bytes) }) {
        Ok(result) -> result
        Error(crash) ->
          json.object([
            #("outcome", json.string("crashed")),
            #("error", json.string(albedo_protect.describe(crash.reason))),
          ])
      }
    Error(_) ->
      json.object([
        #("outcome", json.string("crashed")),
        #("error", json.string("case has no base64 packet")),
      ])
  }
}

fn result_then(
  result: Result(a, e),
  next: fn(a) -> Result(b, Nil),
) -> Result(b, Nil) {
  case result {
    Ok(value) -> next(value)
    Error(_) -> Error(Nil)
  }
}

/// What the driver makes of one packet: `wire.decode`, then `frame.read`.
fn read_kernel_packet(bytes: BitArray) -> Json {
  let outcome = fn(name, fields) {
    json.object([#("outcome", json.string(name)), ..fields])
  }
  case wire.decode(bytes) {
    wire.Framed(seq:, ack:, frame:) -> {
      let read = kernel_frame.read(frame)
      let binary = case bytes {
        <<0, _:bits>> -> True
        _ -> False
      }
      let #(frame, data) = case binary {
        True -> #(
          maps_without([dynamic.string("data")], frame),
          decode.run(frame, decode.at(["data"], decode.bit_array))
            |> option.from_result,
        )
        False -> #(frame, None)
      }
      let status = case read.kind {
        kernel_frame.Done(status: Some(status)) ->
          json.string(cell_status.wire_name(status))
        _ -> json.null()
      }
      outcome("framed", [
        #("seq", json.int(seq)),
        #("ack", json.nullable(ack, json.int)),
        #("kind", json.string(kind_name(read.kind))),
        #("id", json.nullable(read.id, json.string)),
        #("status", status),
        #("frame", json.string(albedo_json.encode(frame))),
        #(
          "data",
          json.nullable(data, fn(d) {
            json.string(bit_array.base64_encode(d, True))
          }),
        ),
      ])
    }
    wire.Acked(ack:) ->
      outcome("acked", [#("ack", json.nullable(ack, json.int))])
    wire.Pong(seq:) -> outcome("pong", [#("seq", json.int(seq))])
    wire.Hello(hello:) ->
      outcome("hello", [#("hello", json.string(albedo_json.encode(hello)))])
    wire.BridgeBundle(bundle:) ->
      outcome("bridge", [#("bundle", json.string(albedo_json.encode(bundle)))])
    wire.Refused(reason:) ->
      outcome("refused", [#("reason", json.string(albedo_json.encode(reason)))])
    wire.Invalid -> outcome("invalid", [])
  }
}

fn kind_name(kind: kernel_frame.Kind) -> String {
  case kind {
    kernel_frame.Ready -> "ready"
    kernel_frame.StartupError -> "startup_error"
    kernel_frame.Done(..) -> "done"
    kernel_frame.Call -> "call"
    kernel_frame.Job -> "job"
    kernel_frame.JobStart -> "job_start"
    kernel_frame.JobStop -> "job_stop"
    kernel_frame.Cleanup -> "cleanup"
    kernel_frame.Cells -> "cells"
    kernel_frame.Jobs -> "jobs"
    kernel_frame.Trace -> "trace"
    kernel_frame.Blob -> "blob"
    kernel_frame.Answer(ask) -> "answer:" <> kernel_frame.ask_name(ask)
    kernel_frame.Other -> "other"
  }
}

// The kernel reading the daemon's packets.

/// One packet the daemon writes.
pub type Packet {
  /// A sequenced frame.
  Sequenced(seq: Int, ack: Int, frame: wire.Outgoing)
  /// `wire.ack_frame`.
  AckOnly(ack: Int)
  /// `wire.ping`.
  Ping(seq: Int)
}

/// Every frame and packet the daemon writes is one the kernel accepts, and
/// the kernel's encoding of the frame reads back as the same value.
pub fn the_kernel_reads_every_daemon_packet(peer: Peer) -> Nil {
  use packets <- albedo_property.run(
    25,
    qcheck.generic_list(packet(), qcheck.bounded_int(1, 40)),
  )
  let results =
    peer.call(
      peer,
      contract,
      "daemon_packets",
      list.map(packets, fn(p) { packet_case(encode_packet(p), None) }),
    )
  list.zip(packets, results)
  |> list.each(fn(pair) {
    let #(packet, result) = pair
    case packet {
      Sequenced(seq:, ack:, frame:) -> {
        let assert Ok(#("frame", Some(got_seq), Some(echoed_bytes))) =
          decode.run(result, framed_result())
          as describe(packet, result)
        assert got_seq == seq
        let assert wire.Framed(
          seq: echo_seq,
          ack: Some(echo_ack),
          frame: echoed,
        ) = wire.decode(echoed_bytes)
          as describe(packet, result)
        assert echo_seq == seq && echo_ack == ack
        let assert Ok(sent) = albedo_json.decode(<<wire.encode(frame):utf8>>)
        assert echoed == sent as describe(packet, result)
        case frame {
          wire.Execute(turn:, cell_metrics:, ..) -> {
            let echoed_turn =
              decode.run(
                echoed,
                decode.at(["turn"], decode.optional(decode.string)),
              )
            assert echoed_turn == Ok(turn) as describe(packet, result)
            let hint =
              decode.run(echoed, decode.at(["cell_metrics_v1"], decode.bool))
            assert { hint == Ok(True) } == cell_metrics
              as describe(packet, result)
          }
          _ -> Nil
        }
      }
      AckOnly(ack:) -> {
        let assert Ok("ack") =
          decode.run(result, decode.at(["outcome"], decode.string))
          as describe(packet, result)
        let assert Ok(got) = decode.run(result, decode.at(["ack"], decode.int))
        assert got == ack
      }
      Ping(seq:) -> {
        let assert Ok("ping") =
          decode.run(result, decode.at(["outcome"], decode.string))
          as describe(packet, result)
        let assert Ok(got) = decode.run(result, decode.at(["ping"], decode.int))
        assert got == seq
      }
    }
  })
}

/// A daemon frame with one constraint the kernel checks broken is refused
/// cleanly: rejected, never accepted, never an exception the link's session
/// does not handle.
pub fn the_kernel_refuses_broken_daemon_frames(peer: Peer) -> Nil {
  use broken <- albedo_property.run(
    25,
    qcheck.generic_list(broken_packet(), qcheck.bounded_int(1, 40)),
  )
  let results =
    peer.call(
      peer,
      contract,
      "daemon_packets",
      list.map(broken, fn(b) { packet_case(b.0, b.1) }),
    )
  list.zip(broken, results)
  |> list.each(fn(pair) {
    let #(#(bytes, declared), result) = pair
    let assert Ok("rejected") =
      decode.run(result, decode.at(["outcome"], decode.string))
      as {
        "kernel did not reject "
        <> string.inspect(#(bit_array.to_string(bytes), declared))
        <> ": "
        <> albedo_json.encode(result)
      }
    Nil
  })
}

/// Regression for 5ee6ab6c8: a host reply the daemon encodes without
/// complaint but nested deeper than Python's `json.loads` recurses. The
/// kernel's reader raised RecursionError, which its socket session does not
/// handle, so the session thread died with a traceback. The reader must
/// refuse it like any frame it cannot take.
///
/// This checks only the kernel's reader. Refusing the frame detaches the
/// session, so keeping such a reply from being sent at all is the daemon's
/// job.
pub fn a_reply_nested_past_the_kernel_reader_reaches_it_as_too_deep(
  peer: Peer,
) -> Nil {
  // wire.reply replaces a host reply deeper than the kernel's reader with a
  // failed one, so the kernel reads the frame and its call fails at once
  // instead of the link detaching and the reply coming back on every attach.
  let nested =
    list.repeat(Nil, 5000)
    |> list.fold(json.null(), fn(inner, _) { json.preprocessed_array([inner]) })
  let reply = wire.Reply(id: "deep", value: rpc.reply(Ok(nested)))
  let assert [result] =
    peer.call(peer, contract, "daemon_packets", [
      packet_case(encode_packet(Sequenced(seq: 1, ack: 0, frame: reply)), None),
    ])
  let assert Ok(#("frame", "deep", False, "too_deep")) =
    decode.run(result, {
      use outcome <- decode.field("outcome", decode.string)
      use id <- decode.subfield(["frame", "id"], decode.string)
      use ok <- decode.subfield(["frame", "value", "ok"], decode.bool)
      use code <- decode.subfield(["frame", "value", "code"], decode.string)
      decode.success(#(outcome, id, ok, code))
    })
    as albedo_json.encode(result)
  Nil
}

fn framed_result() -> decode.Decoder(#(String, Option(Int), Option(BitArray))) {
  use outcome <- decode.field("outcome", decode.string)
  use seq <- decode.optional_field("seq", None, decode.map(decode.int, Some))
  use echoed <- decode.optional_field(
    "echo",
    None,
    decode.then(decode.string, fn(text) {
      case bit_array.base64_decode(text) {
        Ok(bytes) -> decode.success(Some(bytes))
        Error(Nil) -> decode.failure(None, "base64")
      }
    }),
  )
  decode.success(#(outcome, seq, echoed))
}

fn describe(packet: Packet, result: Dynamic) -> String {
  string.inspect(packet) <> " -> " <> albedo_json.encode(result)
}

fn packet_case(bytes: BitArray, declared: Option(Int)) -> Json {
  json.object([
    #("packet", json.string(bit_array.base64_encode(bytes, True))),
    #("declared", json.nullable(declared, json.int)),
  ])
}

fn encode_packet(packet: Packet) -> BitArray {
  case packet {
    Sequenced(seq:, ack:, frame:) ->
      string_tree.to_string(wire.envelope(seq, ack, wire.encode(frame)))
      |> bit_array.from_string
    AckOnly(ack:) -> bit_array.from_string(wire.ack_frame(ack))
    Ping(seq:) -> bit_array.from_string(wire.ping(seq))
  }
}

// Generators.

fn packet() -> Generator(Packet) {
  qcheck.from_weighted_generators(#(8, sequenced()), [
    #(1, qcheck.map(counter(), AckOnly)),
    #(1, qcheck.map(counter(), Ping)),
  ])
}

fn sequenced() -> Generator(Packet) {
  qcheck.map3(counter(), counter(), outgoing(), fn(seq, ack, frame) {
    Sequenced(seq:, ack:, frame:)
  })
}

/// Sequence numbers and acks: small, and some past 2^53, where a JSON
/// reader that goes through doubles loses digits.
fn counter() -> Generator(Int) {
  qcheck.from_generators(qcheck.bounded_int(0, 1000), [
    qcheck.bounded_int(9_007_199_254_740_000, 9_007_199_254_750_000),
  ])
}

fn any_int() -> Generator(Int) {
  qcheck.from_generators(qcheck.small_non_negative_int(), [
    qcheck.uniform_int(),
    qcheck.bounded_int(-9_223_372_036_854_775_808, 9_223_372_036_854_775_807),
  ])
}

fn text() -> Generator(String) {
  qcheck.from_generators(qcheck.string(), [
    // Escapes, quotes, separators JSON writers treat specially, and the
    // astral plane, which UTF-16 encoders write as surrogate pairs.
    qcheck.generic_string(
      qcheck.codepoint_from_strings("\"", [
        "\\", "/", "\u{0}", "\n", "\u{1F}", "\u{7F}", "\u{2028}", "\u{2029}",
        "\u{FEFF}", "\u{FFFF}", "\u{1F600}", "\u{10FFFF}", "é",
      ]),
      qcheck.bounded_int(0, 6),
    ),
  ])
}

fn outgoing() -> Generator(wire.Outgoing) {
  qcheck.from_generators(execute(), [
    qcheck.map2(text(), host_reply(), fn(id, value) { wire.Reply(id:, value:) }),
    qcheck.map2(
      text(),
      qcheck.from_generators(qcheck.return(wire.Deadline), [
        qcheck.return(wire.Cancelled),
      ]),
      fn(id, reason) { wire.Interrupt(id:, reason:) },
    ),
    qcheck.return(wire.Shutdown),
    qcheck.map(text(), fn(id) { wire.JobStop(id:) }),
    qcheck.map2(text(), question(), fn(id, question) {
      wire.Ask(id:, question:)
    }),
    qcheck.map3(text(), text(), json_object(2), fn(id, name, payload) {
      wire.Event(id:, name:, payload:)
    }),
    qcheck.map2(text(), text(), fn(id, path) { wire.Snapshot(id:, path:) }),
    qcheck.map3(text(), text(), qcheck.option_from(text()), fn(id, path, o) {
      wire.Restore(id:, path:, originals: o)
    }),
  ])
}

fn execute() -> Generator(wire.Outgoing) {
  qcheck.map3(
    qcheck.tuple6(
      text(),
      text(),
      qcheck.bool(),
      any_int(),
      qcheck.bool(),
      qcheck.generic_list(text(), qcheck.bounded_int(0, 3)),
    ),
    qcheck.tuple6(
      qcheck.option_from(text()),
      qcheck.option_from(qcheck.float()),
      any_int(),
      any_int(),
      qcheck.bool(),
      any_int(),
    ),
    qcheck.bool(),
    fn(a, b, cell_metrics) {
      let #(id, code, durable, max_edge, text_only, media) = a
      let #(turn, max_fps, clip_room, max_clip_bytes, snapshots, timeout_ms) = b
      wire.Execute(
        id:,
        turn:,
        code:,
        durable:,
        max_edge:,
        text_only:,
        media:,
        max_fps:,
        clip_room:,
        max_clip_bytes:,
        snapshots:,
        cell_metrics:,
        timeout_ms:,
      )
    },
  )
}

fn question() -> Generator(wire.Question) {
  qcheck.from_generators(qcheck.return(wire.JobList), [
    qcheck.map2(
      any_int(),
      qcheck.option_from(qcheck.generic_list(text(), qcheck.bounded_int(0, 3))),
      wire.HookScope,
    ),
    qcheck.map3(text(), qcheck.option_from(any_int()), any_int(), fn(j, o, l) {
      wire.JobRead(job: j, offset: o, limit: l)
    }),
    qcheck.map(text(), fn(cell) { wire.CellClaim(cell:) }),
  ])
}

/// A host's reply as `rpc.reply` writes it, success or failure.
fn host_reply() -> Generator(String) {
  qcheck.from_generators(
    qcheck.map(json_value(3), fn(value) { rpc.reply(Ok(value)) }),
    [
      qcheck.map2(text(), text(), fn(code, message) {
        rpc.reply(Error(#(code, message)))
      }),
    ],
  )
}

fn json_object(depth: Int) -> Generator(Json) {
  qcheck.map2(text(), json_value(depth), fn(key, value) {
    json.object([#(key, value)])
  })
}

fn json_value(depth: Int) -> Generator(Json) {
  let scalar =
    qcheck.from_generators(qcheck.return(json.null()), [
      qcheck.map(qcheck.bool(), json.bool),
      qcheck.map(any_int(), json.int),
      qcheck.map(qcheck.float(), json.float),
      qcheck.map(text(), json.string),
    ])
  case depth {
    0 -> scalar
    _ -> {
      let inner = json_value(depth - 1)
      let small = qcheck.bounded_int(0, 3)
      qcheck.from_weighted_generators(#(3, scalar), [
        #(
          1,
          qcheck.map(qcheck.generic_list(inner, small), json.preprocessed_array),
        ),
        #(
          1,
          qcheck.map(
            qcheck.generic_list(qcheck.tuple2(text(), inner), small),
            fn(fields) {
              // One value per key, as a JSON object holds.
              json.object(dict.to_list(dict.from_list(fields)))
            },
          ),
        ),
      ])
    }
  }
}

/// A daemon packet with one constraint the kernel checks broken, and the
/// length prefix to send it under when that is what is broken.
fn broken_packet() -> Generator(#(BitArray, Option(Int))) {
  use #(seq, frame) <- qcheck.bind(qcheck.tuple2(counter(), outgoing()))
  let assert Ok(fields) =
    albedo_json.decode(<<wire.encode(frame):utf8>>)
    |> result_then(fn(value) {
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result_then(Ok)
    })
  let wrap = wrap_fields(seq, _)
  let required = required_fields(frame)
  let whole =
    string_tree.to_string(wire.envelope(seq, 0, wire.encode(frame)))
    |> bit_array.from_string
  let size = bit_array.byte_size(whole)
  qcheck.from_generators(
    // An unknown frame type.
    qcheck.map(text(), fn(kind) {
      wrap(dict.insert(fields, "type", dynamic.string("x-" <> kind)))
    }),
    [
      // Cut short, so the reader runs out of stream.
      qcheck.map(qcheck.bounded_int(size + 1, size + 100), fn(declared) {
        #(whole, Some(declared))
      }),
      // Over the reader's frame limit.
      qcheck.return(#(whole, Some(max_frame + 1))),
      // Not JSON.
      qcheck.map(qcheck.bounded_int(1, size - 1), fn(cut) {
        let assert Ok(prefix) = bit_array.slice(whole, 0, cut)
        #(prefix, None)
      }),
      ..case required {
        [] -> []
        [first, ..rest] -> {
          let key =
            qcheck.from_generators(
              qcheck.return(first),
              list.map(rest, qcheck.return),
            )
          [
            // A required field missing.
            qcheck.map(key, fn(key) { wrap(dict.delete(fields, key)) }),
            // A field of the wrong JSON type.
            qcheck.map(key, fn(key) {
              let assert Ok(value) = dict.get(fields, key)
              let wrong = case decode.run(value, decode.string) {
                Ok(_) -> dynamic.int(1)
                Error(_) -> dynamic.string("1")
              }
              wrap(dict.insert(fields, key, wrong))
            }),
          ]
        }
      }
    ],
  )
}

fn wrap_fields(
  seq: Int,
  fields: dict.Dict(String, Dynamic),
) -> #(BitArray, Option(Int)) {
  let text =
    albedo_json.encode(dynamic.properties(
      dict.to_list(fields)
      |> list.map(fn(field) { #(dynamic.string(field.0), field.1) }),
    ))
  #(
    string_tree.to_string(wire.envelope(seq, 0, text))
      |> bit_array.from_string,
    None,
  )
}

/// The fields `parse_incoming` requires of each frame, besides `type`.
fn required_fields(frame: wire.Outgoing) -> List(String) {
  case frame {
    wire.Execute(..) -> ["id", "code"]
    wire.Reply(..) -> ["id", "value"]
    wire.Interrupt(..) -> ["id"]
    wire.Shutdown -> []
    wire.JobStop(..) -> ["id"]
    wire.Ask(question: wire.HookScope(..), ..) -> ["id", "epoch", "names"]
    wire.Ask(question: wire.JobList, ..) -> ["id"]
    wire.Ask(question: wire.JobRead(..), ..) -> ["id", "job", "limit"]
    wire.Ask(question: wire.CellClaim(..), ..) -> ["id", "cell"]
    wire.Event(..) -> ["id", "name", "payload"]
    wire.Snapshot(..) | wire.Restore(..) -> ["id", "path"]
  }
}

@external(erlang, "maps", "without")
fn maps_without(keys: List(Dynamic), map: Dynamic) -> Dynamic
