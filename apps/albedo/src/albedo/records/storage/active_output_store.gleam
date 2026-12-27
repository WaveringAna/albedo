//// Spill files and recovery drafts under `<home>/active-output`: one
//// append-only `.data` file and `.meta` lease per spilled segment, a
//// `draft-<session>.json` for inline segments, and `usage.etf` under a 1 GiB
//// cap.
////
//// `.meta` files and `usage.etf` are Erlang external terms. `owner` is stored
//// as an encoded term so dead distributed node atoms never trip `safe`
//// decoding. Spill writers share one home lock; drafts lock per session.

import albedo/platform/host/disk
import albedo_bytes/digest
import albedo_bytes/term
import albedo_bytes/term_codec
import albedo_clock
import albedo_file
import albedo_file/info as file_info
import albedo_process
import albedo_process/pinned
import albedo_protect
import albedo_sdk/http_api
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

const disk = 1_073_741_824

const lease_ms = 900_000

const read_limit = 262_144

const meta_limit = 4096

const unavailable = "active output storage is unavailable"

/// Which stream a segment holds.
pub type OutputKind {
  /// The answer people read.
  Text
  /// The model's reasoning.
  Thinking
}

/// A kind's stored and wire spelling.
pub fn kind_name(kind: OutputKind) -> String {
  case kind {
    Text -> "text"
    Thinking -> "thinking"
  }
}

pub fn parse_kind(name: String) -> Result(OutputKind, Nil) {
  case name {
    "text" -> Ok(Text)
    "thinking" -> Ok(Thinking)
    _ -> Error(Nil)
  }
}

/// Segment identity and recovery metadata stored on a spilled `.meta` file.
pub type SegmentOrigin {
  SegmentOrigin(
    run_id: String,
    message_id: String,
    kind: OutputKind,
    order: Int,
    high_water: Int,
    recoverable: Bool,
  )
}

/// Inline segment persisted in a session recovery draft.
pub type DraftSegment {
  DraftSegment(message_id: String, order: Int, kind: OutputKind, text: String)
}

/// Per-session recovery draft stored under `<home>/active-output`.
pub type Draft {
  Draft(run_id: String, high_water: Int, segments: List(DraftSegment))
}

/// Decoded metadata for an existing spill file belonging to a session.
pub type SpillMeta {
  SpillMeta(
    id: String,
    run_id: String,
    message_id: String,
    /// None for a file whose stored kind is not one albedo writes.
    kind: Option(OutputKind),
    order: Int,
    high_water: Int,
    recoverable: Bool,
  )
}

/// Make a new content id for `session` with its recovery origin.
pub fn create(
  home: String,
  session: String,
  origin: SegmentOrigin,
) -> Result(String, String) {
  guarded(fn() {
    locked(home, fn() {
      use _ <- result.try(ensure_directory(home))
      use count <- result.try(meta_count(home))
      use _ <- result.try(ensure_meta_capacity(home, count))
      let id = digest.hex(crypto.strong_random_bytes(16))
      use _ <- result.try(save(
        meta_path(home, id),
        new_meta(session, process.self(), instance(), 0, origin),
      ))
      case albedo_file.create_exclusive(data_path(home, id), <<>>) {
        Ok(Nil) ->
          albedo_file.change_mode(data_path(home, id), 0o600)
          |> result.replace(id)
          |> result.replace_error(unavailable)
        Error(_) -> {
          albedo_file.delete(meta_path(home, id))
          Error(unavailable)
        }
      }
    })
  })
}

fn ensure_meta_capacity(home: String, count: Int) -> Result(Nil, String) {
  use <- bool.guard(when: count < meta_limit, return: Ok(Nil))
  cleanup(home, albedo_clock.system_ms())
  use after <- result.try(meta_count(home))
  use <- bool.guard(when: after < meta_limit, return: Ok(Nil))
  Error(unavailable)
}

fn ensure_directory(home: String) -> Result(Nil, String) {
  let directory = directory(home)
  case albedo_file.make_directory(directory) {
    Ok(Nil) ->
      albedo_file.change_mode(directory, 0o700)
      |> result.replace_error(unavailable)
    Error(albedo_file.WriteError(reason:)) ->
      case
        reason == atom.create("eexist") && albedo_file.is_directory(directory)
      {
        True -> Ok(Nil)
        False -> Error("active output directory not made")
      }
  }
}

fn meta_count(home: String) -> Result(Int, String) {
  use names <- result.map(
    file_info.list(directory(home)) |> result.replace_error(unavailable),
  )
  list.count(names, fn(name) { albedo_file.extension(name) == ".meta" })
}

/// Store the bytes of `text` beyond what is already stored at `offset`. A
/// capture can flush its pending buffer without returning replacement actor
/// state, so a repeated prefix is skipped.
pub fn append(
  home: String,
  id: String,
  offset: Int,
  text: String,
) -> Result(Nil, String) {
  let text = bit_array.from_string(text)
  case text {
    <<>> -> Ok(Nil)
    _ ->
      guarded(fn() {
        locked(home, fn() { append_locked(home, id, offset, text) })
      })
  }
}

fn append_locked(
  home: String,
  id: String,
  offset: Int,
  text: BitArray,
) -> Result(Nil, String) {
  use <- bool.guard(when: !valid_id(id), return: Error(unavailable))
  use existing <- result.try(file_size(data_path(home, id)))
  use <- bool.guard(when: existing < offset, return: Error(unavailable))
  let skip = int.max(0, existing - offset)
  let length = bit_array.byte_size(text)
  use <- bool.guard(when: skip >= length, return: Ok(Nil))
  use suffix <- result.try(
    bit_array.slice(text, skip, length - skip)
    |> result.replace_error(unavailable),
  )
  let size = bit_array.byte_size(suffix)
  use current <- result.try(usage(home))
  use base <- result.try(case current + size <= disk {
    True -> Ok(current)
    False -> {
      cleanup(home, albedo_clock.system_ms())
      usage(home)
    }
  })
  let reserved = base + size
  use <- bool.guard(when: reserved > disk, return: Error(unavailable))
  use _ <- result.try(save(usage_path(home), reserved))
  case albedo_file.append(data_path(home, id), suffix) {
    Ok(Nil) -> Ok(Nil)
    Error(_) -> {
      let _rolled_back = case file_size(data_path(home, id)) {
        Ok(after) -> save(usage_path(home), base + after - existing)
        Error(_) -> Ok(Nil)
      }
      Error(unavailable)
    }
  }
}

/// Keep `id` readable for `session` for the lease period.
pub fn lease(home: String, session: String, id: String) -> Result(Nil, String) {
  lease_at(home, session, id, albedo_clock.system_ms())
}

/// `lease` at wall-clock time `now`, in milliseconds. Every expiry decision
/// in this module has such a variant, so a test can step past the 15-minute
/// lease without waiting; the daemon calls the plain names.
pub fn lease_at(
  home: String,
  session: String,
  id: String,
  now: Int,
) -> Result(Nil, String) {
  guarded(fn() {
    locked(home, fn() {
      use meta <- result.try(metadata(home, id))
      use owner_session <- result.try(meta_session(meta))
      use <- bool.guard(
        when: owner_session != session,
        return: Error(unavailable),
      )
      save(meta_path(home, id), map_put(Expires, now + lease_ms, meta))
    })
  })
}

/// The owner is done with `id`. A leased content stays until its lease ends.
/// Otherwise it goes now.
pub fn release(home: String, id: String) -> Nil {
  release_at(home, id, albedo_clock.system_ms())
}

/// `release` at wall-clock time `now`.
pub fn release_at(home: String, id: String, now: Int) -> Nil {
  let _released =
    albedo_protect.attempt(fn() {
      locked(home, fn() { release_unlocked(home, id, now) })
    })
  Nil
}

fn release_unlocked(home: String, id: String, now: Int) -> Nil {
  let _released = {
    use meta <- result.try(metadata(home, id))
    use expires <- result.try(meta_expires(meta))
    case expires > now {
      True -> {
        let updated =
          meta
          |> map_put(Owner, atom.to_dynamic(atom.create("none")), _)
          |> map_put(Recoverable, False, _)
        save(meta_path(home, id), updated)
      }
      False -> delete_content(home, id)
    }
  }
  Nil
}

/// Why a stored output cannot be read back.
pub type ReadFailure {
  /// Its lease ended, or it belongs to another session.
  Expired
  /// `offset` falls inside a character, so no page starts there.
  InsideCharacter
  Unreadable
}

/// At most `limit` bytes of `id` from `offset`, ending on a UTF-8 boundary
/// and not past `cutoff`: the text, where it ends, and whether that is the
/// cutoff.
pub fn read(
  home: String,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
  cutoff: Int,
) -> Result(#(String, Int, Bool), ReadFailure) {
  read_at(home, session, id, offset, limit, cutoff, albedo_clock.system_ms())
}

/// `read` at wall-clock time `now`.
pub fn read_at(
  home: String,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
  cutoff: Int,
  now: Int,
) -> Result(#(String, Int, Bool), ReadFailure) {
  let outcome =
    albedo_protect.attempt(fn() {
      use <- bool.guard(when: !valid_id(id), return: Error(Unreadable))
      use <- bool.guard(
        when: offset < 0 || offset > cutoff,
        return: Error(Unreadable),
      )
      use <- bool.guard(
        when: limit <= 0 || limit > read_limit,
        return: Error(Unreadable),
      )
      use file <- result.try(
        locked(home, fn() { open_leased(home, session, id, cutoff, now) }),
      )
      let answer = pread(file, offset, int.min(limit + 4, cutoff - offset))
      let _closed = close(file)
      use bytes <- result.try(
        case answer == atom.to_dynamic(atom.create("eof")) {
          True -> Ok("")
          False ->
            decode.run(answer, decode.at([1], text_bytes()))
            |> result.replace_error(Unreadable)
        },
      )
      // The store holds whole characters, so only an offset inside one
      // starts on a continuation byte.
      case
        http_api.content_slice(
          bytes,
          0,
          int.min(limit, string.code_unit_size(bytes)),
        )
      {
        Ok(#(text, next, _)) ->
          Ok(#(text, offset + next, offset + next == cutoff))
        Error(_) -> Error(InsideCharacter)
      }
    })
  case outcome {
    Ok(Ok(slice)) -> Ok(slice)
    Ok(Error(failure)) -> Error(failure)
    Error(_) -> Error(Unreadable)
  }
}

fn open_leased(
  home: String,
  session: String,
  id: String,
  cutoff: Int,
  now: Int,
) -> Result(File, ReadFailure) {
  use meta <- result.try(read_metadata(home, id))
  use owner_session <- result.try(
    meta_session(meta) |> result.replace_error(Unreadable),
  )
  use expires <- result.try(
    meta_expires(meta) |> result.replace_error(Unreadable),
  )
  use <- bool.guard(
    when: owner_session != session || expires <= now,
    return: Error(Expired),
  )
  use size <- result.try(
    file_size(data_path(home, id)) |> result.replace_error(Unreadable),
  )
  use <- bool.guard(when: cutoff > size, return: Error(Unreadable))
  open(data_path(home, id), [Read, Binary, Raw])
  |> result.replace_error(Unreadable)
}

/// The first sweep after start removes unheld expired files (keeping
/// recoverable spills within `lease_ms`) and recounts usage. Later sweeps
/// filter outside the lock and recheck inside it.
pub fn maintenance(home: String) -> Nil {
  maintenance_at(home, albedo_clock.system_ms())
}

/// `maintenance` at wall-clock time `now`.
pub fn maintenance_at(home: String, now: Int) -> Nil {
  let _maintained =
    albedo_protect.attempt(fn() {
      case pinned.get(recovered_pin(), home) == Ok(True) {
        False -> recover_maintenance(home, now)
        True -> sweep_maintenance(home, now)
      }
    })
  Nil
}

fn recover_maintenance(home: String, now: Int) -> Nil {
  locked(home, fn() {
    cleanup(home, now)
    case is_dir(directory(home)) {
      True ->
        case result.try(disk_bytes(home), save(usage_path(home), _)) {
          Ok(Nil) -> pinned.put(recovered_pin(), home, True)
          Error(_) -> Nil
        }
      False -> pinned.put(recovered_pin(), home, True)
    }
  })
}

fn sweep_maintenance(home: String, now: Int) -> Nil {
  case list_dir(directory(home)) {
    Ok(names) -> list.each(names, sweep_maintenance_entry(home, _, now))
    Error(_) -> Nil
  }
}

fn sweep_maintenance_entry(home: String, name: String, now: Int) -> Nil {
  let _swept =
    albedo_protect.attempt(fn() {
      case removable(home, name, now) {
        True -> locked(home, fn() { cleanup_file(home, name, now) })
        False -> Nil
      }
    })
  Nil
}

/// Writes `draft` to `<home>/active-output/draft-<session>.json` under the
/// session's draft lock.
pub fn save_draft(
  home: String,
  session: String,
  draft: Draft,
) -> Result(Nil, String) {
  use <- bool.guard(when: !valid_session(session), return: Error(unavailable))
  guarded(fn() {
    draft_locked(home, session, fn() {
      use _ <- result.try(ensure_directory(home))
      let encoded =
        json.object([
          #("run_id", json.string(draft.run_id)),
          #("high_water", json.int(draft.high_water)),
          #("created", json.int(albedo_clock.system_ms())),
          #("instance", json.string(instance_hex())),
          #("owner", json.string(pid_string(process.self()))),
          #(
            "segments",
            json.array(draft.segments, fn(segment) {
              json.object([
                #("message_id", json.string(segment.message_id)),
                #("order", json.int(segment.order)),
                #("kind", json.string(kind_name(segment.kind))),
                #("text", json.string(segment.text)),
              ])
            }),
          ),
        ])
        |> json.to_string
      save_bytes(draft_path(home, session), bit_array.from_string(encoded))
    })
  })
}

/// Reads the saved recovery draft for `session`, if present and valid.
pub fn load_draft(home: String, session: String) -> Option(Draft) {
  use <- bool.guard(when: !valid_session(session), return: None)
  albedo_protect.attempt(fn() {
    draft_locked(home, session, fn() {
      case read_file(draft_path(home, session)) {
        Ok(bytes) -> decode_draft(bytes)
        Error(_) -> None
      }
    })
  })
  |> result.unwrap(None)
}

/// Deletes any saved recovery draft for `session`.
pub fn clear_draft(home: String, session: String) -> Nil {
  let _cleared =
    albedo_protect.attempt(fn() {
      use <- bool.guard(when: !valid_session(session), return: Nil)
      draft_locked(home, session, fn() {
        albedo_file.delete(draft_path(home, session))
      })
    })
  Nil
}

/// Returns every decodable `.meta` belonging to `session`, skipping corrupt or
/// foreign-node legacy files.
pub fn list_session_metas(home: String, session: String) -> List(SpillMeta) {
  albedo_protect.attempt(fn() {
    locked(home, fn() {
      case list_dir(directory(home)) {
        Error(_) -> []
        Ok(names) -> list.filter_map(names, read_meta_entry(home, session, _))
      }
    })
  })
  |> result.unwrap([])
}

fn read_meta_entry(
  home: String,
  session: String,
  name: String,
) -> Result(SpillMeta, Nil) {
  use <- bool.guard(
    when: albedo_file.extension(name) != ".meta",
    return: Error(Nil),
  )
  read_spill_meta(home, albedo_file.rootname(name), session)
}

fn read_spill_meta(
  home: String,
  id: String,
  session: String,
) -> Result(SpillMeta, Nil) {
  use meta <- result.try(metadata(home, id) |> result.replace_error(Nil))
  use owner_session <- result.try(
    meta_session(meta) |> result.replace_error(Nil),
  )
  use <- bool.guard(when: owner_session != session, return: Error(Nil))
  Ok(SpillMeta(
    id: id,
    run_id: meta_string(RunId, meta, ""),
    message_id: meta_string(MessageId, meta, id),
    kind: meta_string(Kind, meta, "")
      |> parse_kind
      |> option.from_result,
    order: meta_int(Order, meta, 0),
    high_water: meta_int(HighWater, meta, -1),
    recoverable: meta_bool(Recoverable, meta, False),
  ))
}

/// Reads the whole `.data` file for `id`, trimming any torn trailing UTF-8 sequence.
pub fn read_all(home: String, id: String) -> String {
  albedo_protect.attempt(fn() {
    locked(home, fn() {
      case read_file(data_path(home, id)) {
        Error(_) -> ""
        Ok(bytes) -> decode_valid_utf8(bytes, 3)
      }
    })
  })
  |> result.unwrap("")
}

/// Clears the draft and releases `ids` plus any recoverable metas for `session`.
pub fn finish_recovery(
  home: String,
  session: String,
  ids: List(String),
) -> Nil {
  clear_draft(home, session)
  let extra =
    list_session_metas(home, session)
    |> list.filter_map(fn(meta) {
      case meta.recoverable {
        True -> Ok(meta.id)
        False -> Error(Nil)
      }
    })
  let _finished =
    albedo_protect.attempt(fn() {
      locked(home, fn() {
        list.unique(list.append(ids, extra))
        |> list.each(fn(id) {
          let _released =
            albedo_protect.attempt(fn() {
              release_unlocked(home, id, albedo_clock.system_ms())
            })
          Nil
        })
      })
    })
  Nil
}

/// Remove every content of `session`.
pub fn revoke(home: String, session: String) -> Nil {
  clear_draft(home, session)
  let _revoked =
    albedo_protect.attempt(fn() {
      locked(home, fn() {
        case list_dir(directory(home)) {
          Error(_) -> Nil
          Ok(names) -> list.each(names, revoke_entry(home, session, _))
        }
      })
    })
  Nil
}

fn revoke_entry(home: String, session: String, name: String) -> Nil {
  use <- bool.guard(when: albedo_file.extension(name) != ".meta", return: Nil)
  let id = albedo_file.rootname(name)
  let _deleted =
    albedo_protect.attempt(fn() {
      use meta <- result.try(metadata(home, id))
      use owner_session <- result.try(meta_session(meta))
      use <- bool.guard(when: owner_session != session, return: Ok(Nil))
      delete_content(home, id)
    })
  Nil
}

// ---- cleanup --------------------------------------------------------------------

fn cleanup(home: String, now: Int) -> Nil {
  case list_dir(directory(home)) {
    Ok(names) ->
      list.each(names, fn(name) {
        let _cleaned =
          albedo_protect.attempt(fn() { cleanup_file(home, name, now) })
        Nil
      })
    Error(_) -> Nil
  }
}

/// Whether nothing holds `name`: an undecodable or expired `.meta`, a `.data`
/// without its `.meta`, an expired unheld draft, or a temporary file.
fn removable(home: String, name: String, now: Int) -> Bool {
  case albedo_file.extension(name) {
    ".meta" -> meta_removable(home, albedo_file.rootname(name), now)
    ".data" -> {
      let id = albedo_file.rootname(name)
      valid_id(id) && !albedo_file.is_file(meta_path(home, id))
    }
    ".json" ->
      case string.starts_with(name, "draft-") {
        False -> False
        True ->
          case read_file(albedo_file.join(directory(home), name)) {
            Ok(bytes) -> draft_removable(bytes, now)
            Error(_) -> True
          }
      }
    ".tmp" -> True
    _ -> False
  }
}

fn meta_removable(home: String, id: String, now: Int) -> Bool {
  case metadata(home, id) {
    Error(_) -> True
    Ok(meta) -> {
      let alive =
        map_get(Instance, meta, atom.to_dynamic(atom.create("none")))
        == instance()
        && owner_alive(map_get(
          Owner,
          meta,
          atom.to_dynamic(atom.create("none")),
        ))
      let keep_recoverable =
        meta_bool(Recoverable, meta, False)
        && spill_fresh(data_path(home, id), meta, now)
      use <- bool.guard(when: alive || keep_recoverable, return: False)
      case meta_expires(meta) {
        Ok(expires) -> expires <= now
        Error(_) -> False
      }
    }
  }
}

fn spill_fresh(path: String, meta: Dynamic, now: Int) -> Bool {
  case disk.info(path) {
    Ok(info) if info.size > 0 ->
      info.modified_seconds + lease_ms / 1000 > now / 1000
    _ -> meta_int(Created, meta, 0) + lease_ms > now
  }
}

fn cleanup_file(home: String, name: String, now: Int) -> Nil {
  use <- bool.guard(when: !removable(home, name, now), return: Nil)
  case albedo_file.extension(name) {
    ".tmp" | ".json" ->
      albedo_file.delete(albedo_file.join(directory(home), name))
    _ -> {
      let _deleted = delete_content(home, albedo_file.rootname(name))
      Nil
    }
  }
}

fn delete_content(home: String, id: String) -> Result(Nil, String) {
  let bytes = case file_info.read(data_path(home, id)) {
    Ok(info) -> info.size
    Error(_) -> 0
  }
  use total <- result.try(usage(home))
  use _ <- result.try(case albedo_file.remove(data_path(home, id)) {
    Ok(Nil) -> save(usage_path(home), int.max(0, total - bytes))
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error("active output data not deleted")
      }
  })
  case albedo_file.remove(meta_path(home, id)) {
    Ok(Nil) -> Ok(Nil)
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error("active output lease not deleted")
      }
  }
}

fn disk_bytes(home: String) -> Result(Int, String) {
  case file_info.list(directory(home)) {
    Ok(names) ->
      names
      |> list.filter(fn(name) { albedo_file.extension(name) == ".data" })
      |> list.map(fn(name) {
        case file_info.read(albedo_file.join(directory(home), name)) {
          Ok(info) -> info.size
          Error(_) -> 0
        }
      })
      |> int.sum
      |> Ok
    Error(file_info.Missing) -> Ok(0)
    Error(file_info.Unreadable(_)) -> Error("active output dir unreadable")
  }
}

fn usage(home: String) -> Result(Int, String) {
  case albedo_file.read_detailed(usage_path(home)) {
    Ok(bytes) -> {
      use decoded <- result.try(
        term_codec.decode_safe(bytes) |> result.replace_error(unavailable),
      )
      decode.run(decoded, decode.int) |> result.replace_error(unavailable)
    }
    Error(file_info.Missing) -> disk_bytes(home)
    Error(file_info.Unreadable(_)) -> Error("active output usage unreadable")
  }
}

// ---- metadata -------------------------------------------------------------------

fn new_meta(
  session: String,
  owner: Pid,
  instance: Dynamic,
  expires: Int,
  origin: SegmentOrigin,
) -> Dynamic {
  empty_map()
  |> map_put(Session, session, _)
  |> map_put(Owner, term_codec.encode(owner), _)
  |> map_put(Instance, instance, _)
  |> map_put(Expires, expires, _)
  |> map_put(Created, albedo_clock.system_ms(), _)
  |> map_put(Recoverable, origin.recoverable, _)
  |> map_put(RunId, origin.run_id, _)
  |> map_put(MessageId, origin.message_id, _)
  |> map_put(Kind, kind_name(origin.kind), _)
  |> map_put(Order, origin.order, _)
  |> map_put(HighWater, origin.high_water, _)
}

fn metadata(home: String, id: String) -> Result(Dynamic, String) {
  use <- bool.guard(when: !valid_id(id), return: Error(unavailable))
  use bytes <- result.try(
    albedo_file.read(meta_path(home, id)) |> result.replace_error(unavailable),
  )
  term_codec.decode_safe(bytes) |> result.replace_error(unavailable)
}

fn read_metadata(home: String, id: String) -> Result(Dynamic, ReadFailure) {
  case albedo_file.read_detailed(meta_path(home, id)) {
    Ok(bytes) ->
      term_codec.decode_safe(bytes) |> result.replace_error(Unreadable)
    Error(file_info.Missing) -> Error(Expired)
    Error(file_info.Unreadable(_)) -> Error(Unreadable)
  }
}

fn meta_session(meta: Dynamic) -> Result(String, String) {
  use raw <- result.try(
    albedo_protect.attempt(fn() { map_get_strict(Session, meta) })
    |> result.replace_error(unavailable),
  )
  decode.run(raw, decode.string) |> result.replace_error(unavailable)
}

fn meta_expires(meta: Dynamic) -> Result(Int, String) {
  use raw <- result.try(
    albedo_protect.attempt(fn() { map_get_strict(Expires, meta) })
    |> result.replace_error(unavailable),
  )
  decode.run(raw, decode.int) |> result.replace_error(unavailable)
}

fn meta_bool(key: MetadataKey, meta: Dynamic, default: Bool) -> Bool {
  map_get(key, meta, term.to_dynamic(default))
  |> decode.run(decode.bool)
  |> result.unwrap(default)
}

fn meta_int(key: MetadataKey, meta: Dynamic, default: Int) -> Int {
  map_get(key, meta, term.to_dynamic(default))
  |> decode.run(decode.int)
  |> result.unwrap(default)
}

fn meta_string(key: MetadataKey, meta: Dynamic, default: String) -> String {
  map_get(key, meta, term.to_dynamic(default))
  |> decode.run(decode.string)
  |> result.unwrap(default)
}

/// Decodes `owner` only after the caller verified the same VM `instance`, so
/// dead distributed node atoms are never passed to `binary_to_term([safe])`.
fn owner_alive(raw: Dynamic) -> Bool {
  let pid = case decode.run(raw, decode.bit_array) {
    Ok(bytes) -> term_codec.decode_safe(bytes) |> result.replace_error(Nil)
    Error(_) -> Ok(raw)
  }
  case result.try(pid, albedo_process.decode_pid) {
    Ok(pid) -> process.is_alive(pid)
    Error(Nil) -> False
  }
}

fn decode_valid_utf8(bytes: BitArray, attempts: Int) -> String {
  case bit_array.to_string(bytes) {
    Ok(text) -> text
    Error(_) if attempts > 0 -> {
      let size = bit_array.byte_size(bytes)
      case size > 1 {
        True ->
          case bit_array.slice(bytes, 0, size - 1) {
            Ok(prefix) -> decode_valid_utf8(prefix, attempts - 1)
            Error(_) -> ""
          }
        False -> ""
      }
    }
    Error(_) -> ""
  }
}

fn decode_draft(bytes: BitArray) -> Option(Draft) {
  let decoder = {
    use run_id <- decode.field("run_id", decode.string)
    use high_water <- decode.field("high_water", decode.int)
    use segments <- decode.field(
      "segments",
      decode.list({
        use message_id <- decode.field("message_id", decode.string)
        use order <- decode.field("order", decode.int)
        // Drafts written before thinking was kept hold only text.
        use kind <- decode.optional_field("kind", Text, {
          use name <- decode.then(decode.string)
          case parse_kind(name) {
            Ok(kind) -> decode.success(kind)
            Error(Nil) -> decode.failure(Text, "OutputKind")
          }
        })
        use text <- decode.field("text", decode.string)
        decode.success(DraftSegment(message_id, order, kind, text))
      }),
    )
    decode.success(Draft(run_id, high_water, segments))
  }
  case bit_array.to_string(bytes) {
    Error(_) -> None
    Ok(raw) -> json.parse(raw, decoder) |> option.from_result
  }
}

fn draft_removable(bytes: BitArray, now: Int) -> Bool {
  let decoder = {
    use created <- decode.field("created", decode.int)
    use inst <- decode.optional_field("instance", "", decode.string)
    use owner <- decode.optional_field("owner", "", decode.string)
    decode.success(#(created, inst, owner))
  }
  case bit_array.to_string(bytes) {
    Error(_) -> True
    Ok(raw) ->
      case json.parse(raw, decoder) {
        Error(_) -> True
        Ok(#(created, inst, owner)) -> {
          let alive =
            inst != "" && inst == instance_hex() && pid_string_alive(owner)
          !alive && created + lease_ms <= now
        }
      }
  }
}

/// Write `value` as an external term through a private temporary file.
fn save(path: String, value: a) -> Result(Nil, String) {
  save_bytes(path, term_codec.encode(value))
}

fn save_bytes(path: String, bytes: BitArray) -> Result(Nil, String) {
  let temporary = path <> ".tmp"
  use _ <- result.try(
    albedo_file.write(temporary, <<>>) |> result.replace_error(unavailable),
  )
  use _ <- result.try(
    albedo_file.change_mode(temporary, 0o600)
    |> result.replace_error(unavailable),
  )
  use _ <- result.try(
    albedo_file.write(temporary, bytes) |> result.replace_error(unavailable),
  )
  albedo_file.move(temporary, path) |> result.replace_error(unavailable)
}

/// One rarely installed immutable token distinguishes owner pids across VMs.
fn instance() -> Dynamic {
  let lock = #(atom.create("albedo_active_output"), Instance)
  case pinned.get(instance_pin(), "instance") {
    Ok(id) -> term.to_dynamic(id)
    Error(Nil) ->
      trans(#(lock, process.self()), fn() {
        case pinned.get(instance_pin(), "instance") {
          Ok(id) -> term.to_dynamic(id)
          Error(Nil) -> {
            let id = crypto.strong_random_bytes(16)
            pinned.put(instance_pin(), "instance", id)
            term.to_dynamic(id)
          }
        }
      })
  }
}

// ---- helpers --------------------------------------------------------------------

fn recovered_pin() -> pinned.Pinned(Bool) {
  pinned.new("albedo/records/storage/active_output_store/recovered")
}

fn instance_pin() -> pinned.Pinned(BitArray) {
  pinned.new("albedo/records/storage/active_output_store/instance")
}

// Lock ids keep the plain tuples the native module used:
// `{{albedo_active_output, Home}, Pid}` and
// `{{albedo_active_output_draft, Home, Session}, Pid}`.

fn locked(home: String, run: fn() -> a) -> a {
  trans(#(#(atom.create("albedo_active_output"), home), process.self()), run)
}

fn draft_locked(home: String, session: String, run: fn() -> a) -> a {
  trans(
    #(
      #(atom.create("albedo_active_output_draft"), home, session),
      process.self(),
    ),
    run,
  )
}

fn instance_hex() -> String {
  case decode.run(instance(), decode.bit_array) {
    Ok(bytes) -> bit_array.base16_encode(bytes)
    Error(_) -> ""
  }
}

fn pid_string(pid: Pid) -> String {
  charlist.to_string(erl_pid_to_list(pid))
}

fn pid_string_alive(text: String) -> Bool {
  use <- bool.guard(when: text == "", return: False)
  case
    albedo_protect.attempt(fn() { erl_list_to_pid(binary_to_charlist(text)) })
  {
    Ok(pid) -> process.is_alive(pid)
    Error(_) -> False
  }
}

fn guarded(run: fn() -> Result(a, String)) -> Result(a, String) {
  case albedo_protect.attempt(run) {
    Ok(result) -> result
    Error(_) -> Error(unavailable)
  }
}

fn directory(home: String) -> String {
  albedo_file.join(home, "active-output")
}

fn data_path(home: String, id: String) -> String {
  albedo_file.join(directory(home), id <> ".data")
}

fn meta_path(home: String, id: String) -> String {
  albedo_file.join(directory(home), id <> ".meta")
}

fn usage_path(home: String) -> String {
  albedo_file.join(directory(home), "usage.etf")
}

fn draft_path(home: String, session: String) -> String {
  albedo_file.join(directory(home), "draft-" <> session <> ".json")
}

fn valid_session(session: String) -> Bool {
  session != ""
  && !string.contains(session, "/")
  && !string.contains(session, "..")
}

fn valid_id(id: String) -> Bool {
  string.code_unit_size(id) == 32
  && list.all(string.to_graphemes(id), fn(character) {
    string.contains("0123456789abcdef", character)
  })
}

fn file_size(path: String) -> Result(Int, String) {
  file_info.read(path)
  |> result.map(fn(info) { info.size })
  |> result.replace_error(unavailable)
}

fn text_bytes() -> decode.Decoder(String) {
  decode.bit_array |> decode.map(unsafe_text)
}

type File

type Mode {
  Read
  Binary
  Raw
}

type MetadataKey {
  Session
  Owner
  Instance
  Expires
  Created
  Recoverable
  RunId
  MessageId
  Kind
  Order
  HighWater
}

@external(erlang, "global", "trans")
fn trans(id: #(key, Pid), run: fn() -> a) -> a

fn list_dir(directory: String) -> Result(List(String), file_info.Error) {
  file_info.list(directory)
}

fn is_dir(path: String) -> Bool {
  albedo_file.is_directory(path)
}

fn read_file(path: String) -> Result(BitArray, Nil) {
  albedo_file.read(path)
}

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "pread")
fn pread(file: File, offset: Int, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close(file: File) -> Dynamic

@external(erlang, "maps", "new")
fn empty_map() -> Dynamic

@external(erlang, "maps", "put")
fn map_put(key: MetadataKey, value: a, map: Dynamic) -> Dynamic

@external(erlang, "maps", "get")
fn map_get(key: MetadataKey, map: Dynamic, default: Dynamic) -> Dynamic

@external(erlang, "maps", "get")
fn map_get_strict(key: MetadataKey, map: Dynamic) -> Dynamic

@external(erlang, "erlang", "pid_to_list")
fn erl_pid_to_list(pid: Pid) -> Charlist

@external(erlang, "erlang", "list_to_pid")
fn erl_list_to_pid(text: Dynamic) -> Pid

@external(erlang, "unicode", "characters_to_list")
fn binary_to_charlist(text: String) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_text(bytes: BitArray) -> String
