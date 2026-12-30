//// Two daemons' worth of transfer state in one VM: each is a runtime with an
//// in-memory store, core's schema, and its own home directory. Transfer
//// tests export from one and stage, receive and activate on the other by
//// calling `transfers` directly, as the HTTP adapters do.

import albedo/records/history/conversation
import albedo/records/transfer/transfer as core_transfer
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/session/registry
import albedo/support/store_fixture
import albedo_model as types
import albedo_property/poll
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sdk/transcript_codec
import albedo_sdk/transfer
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import sqlight

pub type Daemon {
  Daemon(host: runtime.Runtime, ledger: store.Store, home: String)
}

/// A daemon with core's tables and no extensions, in a fresh home.
pub fn start() -> Daemon {
  // Export, staging and settling sync every segment file; memory-backed
  // storage keeps that from dominating a property's budget.
  let root = case is_dir("/dev/shm") {
    True -> "/dev/shm"
    False -> "/tmp"
  }
  let home =
    root
    <> "/albedo-transfer-pair-"
    <> charlist.to_string(os_getpid())
    <> "-"
    <> int.to_string(unique_integer([positive()]))
  let _ = ensure_path(home <> "/")
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  Daemon(host, ledger, home)
}

/// An activation that records no relatives.
pub const no_family = transfers.Family("", "", [])

/// A fresh transfer id.
pub fn transfer_id() -> String {
  "0000-" <> int.to_base16(unique_integer([positive()])) <> "-0000"
}

pub fn stop(daemon: Daemon) -> Nil {
  runtime.stop(daemon.host)
  let _ = delete_tree(daemon.home)
  Nil
}

pub fn adapters(daemon: Daemon) -> List(transfer.Adapter) {
  core_transfer.adapters(runtime.installed(daemon.host))
}

/// Creates session `id` in `workspace` with one user row per text.
pub fn session(
  daemon: Daemon,
  id: String,
  workspace: String,
  texts: List(String),
) -> Nil {
  let assert Ok(_) =
    conversation.create(
      daemon.ledger,
      session_info.Info(
        id,
        "fixture",
        workspace,
        "fixture",
        "fixture",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  list.each(texts, fn(text) {
    let saved = transcript_codec.store(transcript_codec.pack(types.User(text)))
    let assert Ok(_) =
      store_fixture.write(
        daemon.ledger,
        "INSERT INTO transcript(session,payload,raw_bytes,row_class) VALUES(?,?,?,'user')",
        [
          sqlight.text(id),
          sqlight.blob(saved.payload),
          sqlight.nullable(sqlight.int, saved.raw_bytes),
        ],
      )
  })
  Nil
}

/// Every byte of each exported segment, read chunk by chunk.
pub fn exported_segments(
  daemon: Daemon,
  id: String,
  manifest: transfers.Manifest,
) -> List(BitArray) {
  list.index_map(manifest.entries, fn(entry, index) {
    read_all(daemon, id, index, entry.segment.bytes, 0, <<>>)
  })
}

fn read_all(
  daemon: Daemon,
  id: String,
  index: Int,
  total: Int,
  offset: Int,
  acc: BitArray,
) -> BitArray {
  case offset >= total {
    True -> acc
    False -> {
      let assert Ok(chunk) =
        transfers.export_chunk(daemon.ledger, daemon.home, id, index, offset)
      let size = bit_array.byte_size(chunk)
      let assert True = size > 0
      read_all(
        daemon,
        id,
        index,
        total,
        offset + size,
        bit_array.append(acc, chunk),
      )
    }
  }
}

/// Exports `session` from `source` and makes it live on `target` under a
/// fresh transfer id, which it answers, as a move's copy and activation do.
pub fn activated(source: Daemon, target: Daemon, session: String) -> String {
  moved(source, target, session, adapters(source), adapters(target))
}

/// As `activated`, with the owners each side declares: an owner the pair
/// does not install, or an older daemon's declaration on the source.
pub fn moved(
  source: Daemon,
  target: Daemon,
  session: String,
  exporting: List(transfer.Adapter),
  importing: List(transfer.Adapter),
) -> String {
  let id = staged(source, target, session, exporting, importing)
  let assert Ok(_) =
    transfers.activate(
      target.ledger,
      target.home,
      importing,
      id,
      [],
      no_family,
      fn(_) { Nil },
    )
  wait_active(target, id, 2000)
  id
}

/// Exports `session` from `source` and stages every segment on `target`,
/// ready to activate, under a fresh transfer id, which it answers.
pub fn staged(
  source: Daemon,
  target: Daemon,
  session: String,
  exporting: List(transfer.Adapter),
  importing: List(transfer.Adapter),
) -> String {
  let id = transfer_id()
  let assert Ok(manifest) =
    transfers.export(source.ledger, source.home, exporting, id, session)
  let assert Ok(_) =
    transfers.stage(
      target.ledger,
      target.home,
      importing,
      [],
      id,
      transfers.encode_manifest(manifest),
      "/destination",
    )
  let _ =
    list.index_map(exported_segments(source, id, manifest), fn(bytes, index) {
      transfers.receive(target.ledger, target.home, id, index, 0, bytes)
    })
  let assert Ok(_) = transfers.ready(target.ledger, target.home, id)
  id
}

fn wait_active(target: Daemon, id: String, tries: Int) -> Nil {
  let active =
    poll.eventually(tries * 5, 5, fn() {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      status.state == transfers.Active
    })
  case active {
    True -> Nil
    False -> {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      panic as { "the import never went live: " <> string.inspect(status) }
    }
  }
}

/// Whether `session` is a live session on `daemon`.
pub fn has_session(daemon: Daemon, session: String) -> Bool {
  let assert Ok(found) =
    store_fixture.read(
      daemon.ledger,
      "SELECT 1 FROM sessions WHERE id=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  found != []
}

fn positive() -> atom.Atom {
  atom.create("positive")
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> Dynamic

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist

/// The text of a user transcript row's payload.
pub fn user_text(payload: BitArray) -> String {
  case transcript_codec.unpack(payload, fn(_) { Error(Nil) }) {
    Ok(types.User(text)) -> text
    other -> panic as { "not a user row: " <> string.inspect(other) }
  }
}
