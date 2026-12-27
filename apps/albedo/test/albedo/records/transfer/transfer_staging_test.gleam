//// A target stages an import chunk by chunk (robot-docs/workspaces.md,
//// "Moving a session"): a chunk at a valid offset extends the segment, a
//// repeat or an empty chunk changes nothing, overlapping bytes must match
//// what arrived, and `ready` verifies every segment, naming and dropping one
//// that fails so it can be sent again. Nothing staged is a live session.
////
//// The model replays generated chunk schedules, with repeats, gaps,
//// corrupted bytes and early `ready` calls, against a real export and a real
//// target store in one VM. End to end, a test could only pick a few such
//// schedules by hand through two daemons.

import albedo/platform/host/disk
import albedo/records/transfer/transfer_files
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers.{type Status, Ready, Refusal, Staging}
import albedo_file
import albedo_property
import albedo_protect
import albedo_sdk/transfer
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/result
import qcheck.{type Generator}

type Op {
  /// A chunk of segment `pick`, at an offset chosen relative to what the
  /// target holds, of `length` bytes, its first byte flipped if `corrupt`.
  /// Most picks land on a segment with bytes: most of core's are empty.
  Send(pick: Int, at: Offset, length: Length, corrupt: Bool)
  Settle
}

type Length {
  Bytes(Int)
  /// From the offset to the segment's end.
  Rest
}

type Offset {
  Start
  Held
  BeforeHeld
  PastHeld
  Anywhere(Int)
}

/// What the target should hold for one segment: the bytes of its partial
/// file, and whether `ready` already verified and kept it.
type Model {
  Model(parts: List(BitArray), settled: List(Bool), ready: Bool)
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn staging_follows_the_received_bytes_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  // One source and one target serve every case: each case moves its own
  // session under its own transfer id.
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  staging_cases(source, target)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn staging_cases(source: Daemon, target: Daemon) -> Nil {
  // Each case exports and imports a whole session, so the gate runs few;
  // test/discovery.sh runs many more.
  use #(texts, ops) <- albedo_property.run(
    8,
    qcheck.tuple2(
      qcheck.generic_list(
        qcheck.map(qcheck.bounded_int(0, 30), fn(n) { string_of(n) }),
        qcheck.bounded_int(0, 3),
      ),
      qcheck.generic_list(op(), qcheck.bounded_int(1, 40)),
    ),
  )
  let id = transfer_pair.transfer_id()
  let moved = "moved-" <> id
  transfer_pair.session(source, moved, "/source", texts)
  let assert Ok(manifest) =
    transfers.export(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      id,
      moved,
    )
  let truth = transfer_pair.exported_segments(source, id, manifest)
  let assert Ok(staged) = stage(target, id, manifest)
  assert staged.received == list.map(truth, fn(_) { 0 })
  let empty =
    Model(
      list.map(truth, fn(_) { <<>> }),
      list.map(truth, fn(_) { False }),
      False,
    )
  let model =
    list.fold(ops, empty, fn(model, op) { step(target, id, truth, model, op) })
  // However far it got, the import is not a session yet.
  assert !transfer_pair.has_session(target, moved)
  // Staged bytes include secrets such as webhook keys: owner-only.
  assert modes(target.home <> "/transfers/" <> id)
  // Sending the rest of every segment makes it ready, after at most one
  // `ready` per segment drops a corrupted one to be sent again.
  let segments = list.count(truth, fn(_) { True })
  assert finish(target, id, truth, segments + 1)
  let _ = model
  Nil
}

fn finish(
  target: Daemon,
  id: String,
  truth: List(BitArray),
  tries: Int,
) -> Bool {
  let assert Ok(status) = transfers.status(target.ledger, target.home, id)
  let _ =
    list.index_map(list.zip(truth, status.received), fn(entry, index) {
      let #(segment, held) = entry
      let rest = slice(segment, held, bit_array.byte_size(segment) - held)
      transfers.receive(target.ledger, target.home, id, index, held, rest)
    })
  case transfers.ready(target.ledger, target.home, id) {
    Ok(status) -> status.state == Ready
    Error(_) if tries > 0 -> finish(target, id, truth, tries - 1)
    Error(_) -> False
  }
}

fn step(
  target: Daemon,
  id: String,
  truth: List(BitArray),
  model: Model,
  op: Op,
) -> Model {
  case op {
    Send(pick:, at:, length:, corrupt:) -> {
      let index = choose(truth, pick)
      let segment = at_index(truth, index)
      let part = at_index(model.parts, index)
      let held = bit_array.byte_size(part)
      let total = bit_array.byte_size(segment)
      let offset = send_offset(at, held, total)
      let length = case length {
        Bytes(n) -> n
        Rest -> int.max(total - offset, 0)
      }
      let bytes = chunk(segment, offset, length, corrupt)
      let length = bit_array.byte_size(bytes)
      let got =
        transfers.receive(target.ledger, target.home, id, index, offset, bytes)
      let overlap = int.min(held - offset, length)
      let accepted =
        !model.ready
        && offset + length <= total
        && offset <= held
        && slice(part, offset, overlap) == slice(bytes, 0, overlap)
      case accepted, got {
        True, Ok(status) -> {
          let part = case offset + length > held {
            True ->
              bit_array.append(
                part,
                slice(bytes, held - offset, length - overlap),
              )
            False -> part
          }
          let model = Model(..model, parts: replace(model.parts, index, part))
          check(status, truth, model)
          model
        }
        False, Error(Refusal(code:, ..)) -> {
          assert code
            == case model.ready {
              True -> "transfer_state"
              False -> "segment_conflict"
            }
          model
        }
        _, _ -> panic as "receive answered differently from the model"
      }
    }
    Settle -> settle_transfer(target, id, model, truth)
  }
}

fn send_offset(at: Offset, held: Int, total: Int) -> Int {
  case at {
    Start -> 0
    Held -> held
    BeforeHeld -> int.max(held - 1, 0)
    PastHeld -> held + 1
    Anywhere(n) -> n % { total + 2 }
  }
}

fn settle_transfer(
  target: Daemon,
  id: String,
  model: Model,
  truth: List(BitArray),
) -> Model {
  let got = transfers.ready(target.ledger, target.home, id)
  case model.ready {
    True -> {
      let assert Ok(status) = got
      assert status.state == Ready
      model
    }
    False -> {
      let #(model, expected) = settle(truth, model)
      case expected, got {
        Ok(Nil), Ok(status) -> {
          assert status.state == Ready
          Model(..model, ready: True)
        }
        Error(code), Error(Refusal(code: found, ..)) -> {
          assert found == code
          let assert Ok(status) =
            transfers.status(target.ledger, target.home, id)
          check(status, truth, model)
          model
        }
        _, _ -> panic as "ready answered differently from the model"
      }
    }
  }
}

/// `ready` walks the segments in order: a kept one stays, a short one stops
/// the walk, a complete one is kept if it is the exported bytes and dropped
/// otherwise.
fn settle(
  truth: List(BitArray),
  model: Model,
) -> #(Model, Result(Nil, String)) {
  let indexed = list.index_map(truth, fn(segment, index) { #(index, segment) })
  list.fold_until(indexed, #(model, Ok(Nil)), fn(acc, entry) {
    let #(model, _) = acc
    let #(index, segment) = entry
    let part = at_index(model.parts, index)
    case
      at_index(model.settled, index),
      bit_array.byte_size(part) == bit_array.byte_size(segment),
      part == segment
    {
      True, _, _ -> list.Continue(acc)
      False, False, _ -> list.Stop(#(model, Error("segment_incomplete")))
      False, True, True ->
        list.Continue(#(
          Model(
            ..model,
            parts: replace(model.parts, index, <<>>),
            settled: replace(model.settled, index, True),
          ),
          Ok(Nil),
        ))
      False, True, False ->
        list.Stop(#(
          Model(..model, parts: replace(model.parts, index, <<>>)),
          Error("segment_invalid"),
        ))
    }
  })
}

fn check(status: Status, truth: List(BitArray), model: Model) -> Nil {
  assert status.state == Staging
  let expected =
    list.zip(list.zip(truth, model.parts), model.settled)
    |> list.map(fn(entry) {
      let #(#(segment, part), settled) = entry
      case settled {
        True -> bit_array.byte_size(segment)
        False -> bit_array.byte_size(part)
      }
    })
  assert status.received == expected
  Nil
}

/// A transfer id is one intent: the same export and stage answer the same,
/// and another session or manifest under the id is refused.
pub fn a_transfer_id_keeps_its_intent_test() -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  transfer_pair.session(source, "moved", "/source", ["one"])
  transfer_pair.session(source, "other", "/source", ["two"])
  let adapters = transfer_pair.adapters(source)
  let id = transfer_pair.transfer_id()
  let assert Ok(manifest) =
    transfers.export(source.ledger, source.home, adapters, id, "moved")
  assert transfers.export(source.ledger, source.home, adapters, id, "moved")
    == Ok(manifest)
  let assert Error(Refusal(code: "transfer_conflict", ..)) =
    transfers.export(source.ledger, source.home, adapters, id, "other")
  let assert Ok(first) = stage(target, id, manifest)
  assert stage(target, id, manifest) == Ok(first)
  let changed =
    transfers.Manifest(..manifest, watermark: manifest.watermark + 1)
  let assert Error(Refusal(code: "transfer_conflict", ..)) =
    stage(target, id, changed)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn stage(
  target: Daemon,
  id: String,
  manifest: transfers.Manifest,
) -> Result(Status, transfers.Refusal) {
  transfers.stage(
    target.ledger,
    target.home,
    transfer_pair.adapters(target),
    [],
    id,
    transfers.encode_manifest(manifest),
    "/destination",
  )
}

fn op() -> Generator(Op) {
  let offset =
    qcheck.from_generators(qcheck.return(Start), [
      qcheck.return(Held),
      qcheck.return(BeforeHeld),
      qcheck.return(PastHeld),
      qcheck.map(qcheck.bounded_int(0, 1000), Anywhere),
    ])
  qcheck.from_weighted_generators(
    #(
      8,
      qcheck.map4(
        qcheck.bounded_int(0, 99),
        offset,
        qcheck.from_generators(qcheck.return(Rest), [
          qcheck.map(qcheck.bounded_int(0, 8), Bytes),
          qcheck.map(qcheck.bounded_int(0, 200), Bytes),
        ]),
        qcheck.from_weighted_generators(#(5, qcheck.return(False)), [
          #(1, qcheck.return(True)),
        ]),
        Send,
      ),
    ),
    [#(1, qcheck.return(Settle))],
  )
}

/// `length` bytes of `segment` from `offset`, padded past its end so a chunk
/// can run over, with the first byte flipped when `corrupt`.
fn chunk(
  segment: BitArray,
  offset: Int,
  length: Int,
  corrupt: Bool,
) -> BitArray {
  let padded = bit_array.append(segment, pad(offset + length))
  let bytes = slice(padded, offset, length)
  case corrupt, bytes {
    True, <<first, rest:bits>> -> <<{ { first + 1 } % 256 }, rest:bits>>
    _, _ -> bytes
  }
}

fn pad(n: Int) -> BitArray {
  case n <= 0 {
    True -> <<>>
    False -> <<7, pad(n - 1):bits>>
  }
}

fn slice(bytes: BitArray, from: Int, length: Int) -> BitArray {
  case length <= 0 {
    True -> <<>>
    False -> bit_array.slice(bytes, from, length) |> result.unwrap(<<>>)
  }
}

/// Segment `pick` counts among those with bytes, nine times in ten, and
/// among all of them otherwise.
fn choose(truth: List(BitArray), pick: Int) -> Int {
  let indexed = list.index_map(truth, fn(segment, index) { #(index, segment) })
  let full =
    list.filter(indexed, fn(entry) { bit_array.byte_size(entry.1) > 0 })
  let from = case pick % 10, full {
    0, _ | _, [] -> indexed
    _, _ -> full
  }
  at_index(from, pick / 10 % list.length(from)).0
}

fn at_index(items: List(a), index: Int) -> a {
  let assert [item, ..] = list.drop(items, index)
  item
}

fn replace(items: List(a), index: Int, value: a) -> List(a) {
  list.index_map(items, fn(item, i) {
    case i == index {
      True -> value
      False -> item
    }
  })
}

fn string_of(n: Int) -> String {
  case n <= 0 {
    True -> ""
    False -> "é" <> string_of(n - 1)
  }
}

/// Every directory under `root` is 0700 and every file 0600.
fn modes(root: String) -> Bool {
  let assert Ok(info) = read_file_info(root)
  let assert Ok(#(kind, mode)) =
    decode.run(info, {
      use kind <- decode.field(2, atom.decoder())
      use mode <- decode.field(7, decode.int)
      decode.success(#(atom.to_string(kind), mode))
    })
  case kind {
    "directory" -> {
      let assert Ok(names) = disk.names(root)
      mode % 0o1000 == 0o700
      && list.all(names, fn(name) { modes(root <> "/" <> name) })
    }
    _ -> mode % 0o1000 == 0o600
  }
}

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

pub fn file_segment_storage_error_keeps_part_while_digest_mismatch_drops_it_test() -> Nil {
  let source = transfer_pair.start()
  use <- albedo_protect.finally(after: fn() { transfer_pair.stop(source) })
  let target = transfer_pair.start()
  use <- albedo_protect.finally(after: fn() { transfer_pair.stop(target) })

  let payload = <<"hello file transfer">>
  let blob_adapter =
    transfer.Adapter(..transfer.declare("blob", [], []), files: fn(_) {
      Ok([transfer.Contents("payload.bin", payload)])
    })
  let source_adapters =
    list.append(transfer_pair.adapters(source), [blob_adapter])
  let target_adapters =
    list.append(transfer_pair.adapters(target), [blob_adapter])

  // Digesting a directory fails at open/read rather than computing a digest.
  let assert Error(_) = transfer_files.digest(target.home)

  // Case 1: unreadable staged .part fails as storage and is NOT deleted.
  let id = transfer_pair.transfer_id()
  let session = "moved-" <> id
  transfer_pair.session(source, session, "/source", ["one"])
  let assert Ok(manifest) =
    transfers.export(source.ledger, source.home, source_adapters, id, session)
  let truth = transfer_pair.exported_segments(source, id, manifest)
  let assert Ok(_) =
    transfers.stage(
      target.ledger,
      target.home,
      target_adapters,
      [],
      id,
      transfers.encode_manifest(manifest),
      "/destination",
    )
  let assert [file_index] =
    list.index_map(manifest.entries, fn(entry, idx) { #(idx, entry.kind) })
    |> list.filter_map(fn(pair) {
      case pair.1 {
        transfers.File -> Ok(pair.0)
        transfers.Rows -> Error(Nil)
      }
    })
  let _ =
    list.index_map(truth, fn(bytes, index) {
      let assert Ok(_) =
        transfers.receive(target.ledger, target.home, id, index, 0, bytes)
      Nil
    })
  let part =
    target.home
    <> "/transfers/"
    <> id
    <> "/import/"
    <> int.to_string(file_index)
    <> ".part"
  check_unreadable_part(target, id, part)

  check_corrupt_segment(
    source,
    target,
    source_adapters,
    target_adapters,
    file_index,
  )
}

fn check_unreadable_part(target: Daemon, id: String, part: String) -> Nil {
  let assert Ok(Nil) = albedo_file.change_mode(part, 0o000)
  use <- albedo_protect.finally(after: fn() {
    let _ = albedo_file.change_mode(part, 0o600)
    Nil
  })
  // When the process is non-root, chmod 000 makes digest fail with eacces.
  case transfer_files.digest(part) {
    Error(_) -> {
      let assert Error(Refusal(code: "storage", ..)) =
        transfers.ready(target.ledger, target.home, id)
      assert transfer_files.is_regular(part)
      let assert Ok(Nil) = albedo_file.change_mode(part, 0o600)
      let assert Ok(status) = transfers.ready(target.ledger, target.home, id)
      assert status.state == Ready
    }
    Ok(_) -> {
      let assert Ok(Nil) = albedo_file.change_mode(part, 0o600)
      Nil
    }
  }
}

fn check_corrupt_segment(
  source: Daemon,
  target: Daemon,
  source_adapters: List(transfer.Adapter),
  target_adapters: List(transfer.Adapter),
  file_index: Int,
) -> Nil {
  // Case 2: digest mismatch on a readable file segment returns segment_invalid
  // and deletes .part so it can be sent again.
  let id2 = transfer_pair.transfer_id()
  let session2 = "moved-" <> id2
  transfer_pair.session(source, session2, "/source", ["two"])
  let assert Ok(manifest2) =
    transfers.export(source.ledger, source.home, source_adapters, id2, session2)
  let truth2 = transfer_pair.exported_segments(source, id2, manifest2)
  let assert Ok(_) =
    transfers.stage(
      target.ledger,
      target.home,
      target_adapters,
      [],
      id2,
      transfers.encode_manifest(manifest2),
      "/destination",
    )
  let _ =
    list.index_map(truth2, fn(bytes, index) {
      let sent = case index == file_index {
        True -> chunk(bytes, 0, bit_array.byte_size(bytes), True)
        False -> bytes
      }
      let assert Ok(_) =
        transfers.receive(target.ledger, target.home, id2, index, 0, sent)
      Nil
    })
  let part2 =
    target.home
    <> "/transfers/"
    <> id2
    <> "/import/"
    <> int.to_string(file_index)
    <> ".part"
  let assert Error(Refusal(code: "segment_invalid", ..)) =
    transfers.ready(target.ledger, target.home, id2)
  assert !transfer_files.is_regular(part2)
}
