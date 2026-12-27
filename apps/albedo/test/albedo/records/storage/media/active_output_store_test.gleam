//// Spill files behind active output (`storage/active_output_store`): a
//// captured spill stays readable to its session for the 15-minute lease
//// even after its owner releases it, then reads as expired and the sweep
//// removes it; a deleted session's spills and draft go at once; a spill that
//// cannot be read or created makes the capture unavailable rather than
//// wrong; recovery survives an unreadable neighbour's metadata; and a read
//// from inside a character is refused as an invalid offset.
////
//// The end-to-end tests waited out or corrupted these through a daemon. The
//// store takes `now` through its `*_at` variants and runs on a temporary
//// home, so each rule is checked at its exact boundary.

import albedo/observation/active_output
import albedo/records/storage/active_output_store.{SegmentOrigin, Text}
import albedo/support/scratch
import albedo_bytes/term_codec
import albedo_file
import albedo_file/info
import albedo_property
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import qcheck

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(path: String) -> Dynamic

@external(erlang, "file", "list_dir")
fn list_dir(path: String) -> Result(List(Charlist), Dynamic)

@external(erlang, "maps", "put")
fn map_put(key: Atom, value: a, map: Dynamic) -> Dynamic

const lease = 900_000

/// The sweep measures age from the data file's mtime. Start one millisecond
/// into that second so a lease rounded to whole seconds expires too early.
fn just_after_write(home: String, id: String) -> Int {
  let assert Ok(data) = info.read(home <> "/active-output/" <> id <> ".data")
  data.mtime * 1000 + 1
}

fn spill(home: String, session: String, text: String) -> String {
  let assert Ok(id) =
    active_output_store.create(
      home,
      session,
      SegmentOrigin("run", "message", Text, 0, 0, True),
    )
  let assert Ok(Nil) = active_output_store.append(home, id, 0, text)
  id
}

fn files(home: String, extension: String) -> List(String) {
  case list_dir(home <> "/active-output") {
    Ok(names) ->
      names
      |> list.map(charlist.to_string)
      |> list.filter(string.ends_with(_, extension))
    Error(_) -> []
  }
}

pub fn a_released_lease_reads_until_it_ends_then_is_swept_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let id = spill(home, "session", "spilled α")
  let now = just_after_write(home, id)
  let assert Ok(Nil) = active_output_store.lease_at(home, "session", id, now)
  active_output_store.release_at(home, id, now)
  let read = fn(session, at) {
    active_output_store.read_at(home, session, id, 0, 4096, 10, at)
  }
  // A capture keeps the content readable after its owner lets go.
  assert read("session", now + lease - 1) == Ok(#("spilled α", 10, True))
  assert read("other", now) == Error(active_output_store.Expired)
  assert read("session", now + lease) == Error(active_output_store.Expired)
  active_output_store.maintenance_at(home, now + lease - 1)
  assert files(home, ".data") != []
  active_output_store.maintenance_at(home, now + lease)
  assert files(home, ".data") == []
  assert files(home, ".meta") == []
  scratch.cleanup(home)
}

pub fn a_held_spill_outlives_its_lease_until_released_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let id = spill(home, "session", "held")
  let now = just_after_write(home, id)
  let assert Ok(Nil) = active_output_store.lease_at(home, "session", id, now)
  // Its owner, this process, is alive: a sweep past the lease keeps it.
  active_output_store.maintenance_at(home, now + 2 * lease)
  assert files(home, ".data") != []
  // Released after its lease and its spill window, it goes at once.
  active_output_store.release_at(home, id, now + 2 * lease)
  assert files(home, ".data") == []
  scratch.cleanup(home)
}

pub fn revoking_a_session_removes_only_its_spills_and_draft_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let _ = spill(home, "deleted", "gone")
  let kept = spill(home, "kept", "stays")
  let projection =
    active_output.new(home, "deleted", "generation")
    |> active_output.observe("run", "m", Text, "draft text", None)
    |> active_output.flush_blocks
  let _ = projection
  assert active_output_store.load_draft(home, "deleted") != None
  active_output_store.revoke(home, "deleted")
  assert active_output_store.load_draft(home, "deleted") == None
  assert list.map(
      active_output_store.list_session_metas(home, "deleted"),
      fn(meta) { meta.id },
    )
    == []
  assert list.map(
      active_output_store.list_session_metas(home, "kept"),
      fn(meta) { meta.id },
    )
    == [kept]
  scratch.cleanup(home)
}

/// Over 64 KiB, so the delta spills.
fn large() -> String {
  string.repeat("spilled head ", 6000)
}

pub fn an_unreadable_spill_makes_the_capture_unavailable_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let projection =
    active_output.new(home, "session", "generation")
    |> active_output.observe("run", "m", Text, large(), None)
  let assert [data] = files(home, ".data")
  let path = home <> "/active-output/" <> data
  let _ = delete(path)
  let _ = make_dir(path)
  let assert Error(_) = active_output.contents(projection)
  // The next attempt starts clean.
  let projection =
    active_output.retry(projection)
    |> active_output.observe("run", "m", Text, "after", None)
  assert active_output.contents(projection) == Ok([#(Text, "after", None)])
  scratch.cleanup(home)
}

pub fn a_spill_that_cannot_be_made_is_unavailable_not_truncated_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  // The spill directory's place is taken by a file.
  let _ = write_file(home <> "/active-output", <<"not a directory">>)
  let projection =
    active_output.new(home, "session", "generation")
    |> active_output.observe("run", "m", Text, "inline ", None)
    |> active_output.observe("run", "m", Text, large(), None)
  let assert Error(_) = active_output.capture(projection)
  // A failed attempt does not poison the next one, while it stays inline.
  let projection =
    active_output.retry(projection)
    |> active_output.observe("run", "m", Text, "small", None)
  assert active_output.contents(projection) == Ok([#(Text, "small", None)])
  scratch.cleanup(home)
}

pub fn recovery_reads_a_spilled_tail_past_an_unreadable_neighbour_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let tail = "appended tail α🙂"
  let _ =
    active_output.new(home, "session", "generation")
    |> active_output.observe("run", "m", Text, large(), None)
    |> active_output.observe("run", "m", Text, tail, None)
    |> active_output.flush_blocks
  let _ =
    write_file(home <> "/active-output/" <> string.repeat("0", 32) <> ".meta", <<
      131,
      "bad",
    >>)
  let recovered = active_output.recover(home, "session", 0)
  assert recovered.segments == [#(Text, large() <> tail)]
  active_output.finish_recovery(home, "session", recovered.ids)
  assert files(home, ".data") == []
  scratch.cleanup(home)
}

/// A page starts at any offset on a character boundary. An offset inside a
/// character, which a signed `next` token can still carry, is refused as
/// such, not reported as unavailable content.
pub fn an_offset_inside_a_character_is_refused_test() -> Nil {
  let home = scratch.directory("active-output-offsets-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let scalar =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("é"),
      qcheck.return("€"),
      qcheck.return("🙂"),
    ])
  use scalars <- albedo_property.run(
    24,
    albedo_property.sequence([#(1, scalar)], 1, 12),
  )
  let text = string.concat(scalars)
  let size = string.code_unit_size(text)
  let id = spill(home, "session", text)
  let now = just_after_write(home, id)
  let assert Ok(Nil) = active_output_store.lease_at(home, "session", id, now)
  let starts =
    list.scan(scalars, 0, fn(at, scalar) { at + string.code_unit_size(scalar) })
  use _, offset <- int.range(from: 0, to: size + 1, with: Nil)
  let read =
    active_output_store.read_at(home, "session", id, offset, 4096, size, now)
  case list.contains([0, ..starts], offset) {
    True -> {
      let assert Ok(rest) =
        bit_array.slice(<<text:utf8>>, offset, size - offset)
      let assert Ok(rest) = bit_array.to_string(rest)
      assert read == Ok(#(rest, size, True))
    }
    False -> {
      assert read == Error(active_output_store.InsideCharacter)
    }
  }
}

fn rewrite_meta(
  home: String,
  id: String,
  update: fn(Dynamic) -> Dynamic,
) -> Nil {
  let path = home <> "/active-output/" <> id <> ".meta"
  let assert Ok(bytes) = albedo_file.read(path)
  let assert Ok(meta) = term_codec.decode_safe(bytes)
  let assert Ok(Nil) = albedo_file.write(path, term_codec.encode(update(meta)))
  Nil
}

pub fn malformed_expiry_preserves_live_and_recoverable_spills_test() -> Nil {
  let home = scratch.directory("active-output-malformed-expiry-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let assert Ok(live_id) =
    active_output_store.create(
      home,
      "session",
      SegmentOrigin("run", "live", Text, 0, 0, False),
    )
  let assert Ok(Nil) = active_output_store.append(home, live_id, 0, "live data")
  rewrite_meta(home, live_id, map_put(atom.create("expires"), "bad", _))

  let assert Ok(recoverable_id) =
    active_output_store.create(
      home,
      "session",
      SegmentOrigin("run", "rec", Text, 1, 0, True),
    )
  let assert Ok(Nil) =
    active_output_store.append(home, recoverable_id, 0, "recoverable data")
  rewrite_meta(home, recoverable_id, fn(meta) {
    meta
    |> map_put(atom.create("instance"), <<"other-vm">>, _)
    |> map_put(atom.create("expires"), "bad", _)
  })

  let assert Ok(unheld_id) =
    active_output_store.create(
      home,
      "session",
      SegmentOrigin("run", "unheld", Text, 2, 0, False),
    )
  let assert Ok(Nil) =
    active_output_store.append(home, unheld_id, 0, "unheld data")
  rewrite_meta(home, unheld_id, fn(meta) {
    meta
    |> map_put(atom.create("instance"), <<"other-vm">>, _)
    |> map_put(atom.create("expires"), "bad", _)
  })

  let now = just_after_write(home, recoverable_id)
  active_output_store.maintenance_at(home, now)
  active_output_store.maintenance_at(home, now + 2 * lease)
  let remaining = files(home, ".data")
  assert list.contains(remaining, live_id <> ".data")
  assert list.contains(remaining, recoverable_id <> ".data")
  assert list.contains(remaining, unheld_id <> ".data")
}

pub fn failed_usage_save_retries_recovery_on_next_maintenance_test() -> Nil {
  let home = scratch.directory("active-output-recover-retry-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let id = spill(home, "session", "recount me")
  let now = just_after_write(home, id)
  let usage = home <> "/active-output/usage.etf"
  let _ = delete(usage)
  let _ = make_dir(usage)
  // First maintenance sweep cannot save usage.etf because a directory blocks it.
  active_output_store.maintenance_at(home, now)
  let _ = del_dir(usage)
  assert albedo_file.read(usage) == Error(Nil)
  // Because recovery did not mark itself done on save failure, the next sweep
  // recounts and writes usage.etf.
  active_output_store.maintenance_at(home, now)
  let assert Ok(bytes) = albedo_file.read(usage)
  let assert Ok(term) = term_codec.decode_safe(bytes)
  assert decode.run(term, decode.int) == Ok(10)
}
