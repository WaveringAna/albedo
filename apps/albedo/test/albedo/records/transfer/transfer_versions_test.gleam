//// A move between daemons of different versions (robot-docs/workspaces.md,
//// "Moving a session"). A defect here changes the columns this daemon
//// exports for letters and webhook deliveries, which a daemon from before
//// letters were filed refuses; leaves a webhook delivery an older daemon
//// posted as an unfiled letter missing from its hook's receipts after the
//// import goes live; or lets a hook's signing key verify deliveries on the
//// target, whether this daemon's export carried it or an older one did.
////
//// The source and targets are in-process daemons (`transfer_pair`) with the
//// webhooks tables. An older source is this one with the schema and the
//// declaration such a daemon had: its letters unfiled, its hooks' key in
//// `secret` with no `secret_ref` column, and nothing redacted on export.

import albedo/records/history/history
import albedo/records/storage/inbox
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers
import albedo/support/store_fixture
import albedo_ext_webhooks/ledger as hooks
import albedo_ext_webhooks/transfer as webhook_transfer
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sqlite
import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/string
import sqlight

/// The columns daemons from before letters were filed export for these
/// tables. A daemon refuses a segment whose columns its table lacks, so a
/// move to such a daemon works only while these stay the same.
const mail_columns = [
  "id", "recipient", "sender", "sender_name", "kind", "body", "created_at",
  "delivered_at", "delivery_owner", "attempts", "last_error", "position",
  "display", "payload", "dropped_at", "deliver", "key", "held_until",
]

const delivery_columns = [
  "id", "hook", "name", "session", "body", "body_sha256", "event_key",
  "received_at", "delivered_at", "attempts", "last_error",
]

pub fn a_fork_moves_without_the_local_pool_test() -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  let text =
    list.repeat(Nil, 300)
    |> list.index_map(fn(_, i) { int.to_string(i) })
    |> string.join(" test ")
  transfer_pair.session(source, "owner", "/source", [text])
  let assert Ok(_) = history.fork(source.ledger, [], "owner", "copy", 1)
  let assert Ok([2]) =
    store_fixture.read(
      source.ledger,
      "SELECT count(payload_id) FROM transcript",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let _ = transfer_pair.activated(source, target, "copy")
  let assert Ok([payload]) =
    store_fixture.read(
      target.ledger,
      "SELECT payload FROM transcript WHERE payload_id IS NULL",
      [],
      decode.field(0, decode.bit_array, decode.success),
    )
  assert transfer_pair.user_text(payload) == text
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

const key = "the hook's signing key"

const body = <<"{\"status\":\"down\"}":utf8>>

pub fn moves_carry_receipts_and_no_usable_key_across_versions_test() -> Nil {
  let source = webhooks(transfer_pair.start())
  let session = "receipts-" <> transfer_pair.transfer_id()
  transfer_pair.session(source, session, "/source", ["moved row"])
  let assert Ok(_) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO webhook_hooks(id,session,name,secret,enabled) VALUES('moved-hook',?,'alerts',?,1)",
      [sqlight.text(session), sqlight.text(key)],
    )
  // Delivered to the session as a letter an older daemon posted unfiled.
  let assert Ok(_) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO webhook_deliveries(id,hook,name,session,body,body_sha256) VALUES('delivery','moved-hook','alerts',?,?,'digest')",
      [sqlight.text(session), sqlight.blob(body)],
    )
  let assert Ok(_) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at,key) VALUES('delivery',?,'alerts','webhook','{}',1,2,NULL)",
      [sqlight.text(session)],
    )
  let signature =
    "sha256="
    <> bit_array.base16_encode(crypto.hmac(body, crypto.Sha256, <<key:utf8>>))
  assert hooks.verify(body, signature, key, "sha256=")

  // This daemon's export. Extensions follow the core, whose sessions their
  // rows refer to.
  let current =
    list.append(transfer_pair.adapters(source), [webhook_transfer.adapter()])
  let id = transfer_pair.transfer_id()
  let assert Ok(manifest) =
    transfers.export(source.ledger, source.home, current, id, session)
  assert columns(manifest, "core", "mail") == mail_columns
  assert columns(manifest, "webhooks", "webhook_deliveries") == delivery_columns
  let hook_bytes = segment(source, id, manifest, "webhooks", "webhook_hooks")
  assert !contains(hook_bytes, <<key:utf8>>)
  let target = webhooks(transfer_pair.start())
  let _ = transfer_pair.moved(source, target, session, current, current)
  arrived(target, signature)
  // It leaves turned off, as its key could be read from the archive.
  let assert [#(0, _)] = hook(target)
  transfer_pair.stop(target)

  // An older daemon's export of the same session carries the key itself,
  // turned on, and has no column for a compressed row's size.
  let assert Ok(_) =
    store.writing(source.ledger, albedo_sqlite.exec(
      "ALTER TABLE webhook_hooks DROP COLUMN secret_ref;
       ALTER TABLE transcript DROP COLUMN raw_bytes",
      on: _,
    ))
  let older =
    list.append(transfer_pair.adapters(source), [
      transfer.Adapter(..webhook_transfer.adapter(), redacted: [], disabled: []),
    ])
  let target = webhooks(transfer_pair.start())
  let transfer = transfer_pair.moved(source, target, session, older, current)
  arrived(target, signature)
  let assert Ok([payload]) =
    store_fixture.read(
      target.ledger,
      "SELECT payload FROM transcript WHERE raw_bytes IS NULL",
      [],
      decode.field(0, decode.bit_array, decode.success),
    )
  assert transfer_pair.user_text(payload) == "moved row"
  // The move names the hook to set up again.
  let assert Ok(status) = transfers.status(target.ledger, target.home, transfer)
  assert list.any(status.lost, string.contains(_, "moved-hook"))
  transfer_pair.stop(target)
  transfer_pair.stop(source)
}

/// The moved hook's delivery shows among its delivered receipts, and the
/// key it was signed with verifies nothing here.
fn arrived(target: Daemon, signature: String) -> Nil {
  let receipts = fn(state) {
    let assert Ok(found) =
      hooks.receipts(
        extension.unscoped(target.ledger),
        "moved-hook",
        state,
        "",
        50,
      )
    list.map(found, fn(receipt) { receipt.id })
  }
  assert receipts("delivered") == ["delivery"]
  assert receipts("pending") == []
  let assert [#(_, column)] = hook(target)
  case credentials.resolve(Error("no staged keys"), "moved-hook", column) {
    Ok(secret) -> {
      assert !hooks.verify(body, signature, secret, "sha256=")
    }
    Error(_) -> Nil
  }
}

/// The moved hook as the target stores it: whether it is on, and its key.
fn hook(target: Daemon) -> List(#(Int, credentials.SecretColumn)) {
  let assert Ok(found) =
    store_fixture.read(
      target.ledger,
      "SELECT enabled, secret, secret_ref FROM webhook_hooks WHERE id='moved-hook'",
      [],
      {
        use enabled <- decode.field(0, decode.int)
        use secret <- decode.field(1, decode.string)
        use marker <- decode.field(2, decode.optional(decode.string))
        decode.success(#(enabled, credentials.SecretColumn(secret, marker)))
      },
    )
  found
}

fn webhooks(daemon: Daemon) -> Daemon {
  let assert Ok(Nil) =
    hooks.initialise(extension.unscoped(daemon.ledger), inbox.extension_inbox())
  daemon
}

fn columns(
  manifest: transfers.Manifest,
  owner: String,
  name: String,
) -> List(String) {
  let assert Ok(entry) = find(manifest, owner, name)
  entry.segment.columns
}

fn segment(
  source: Daemon,
  id: String,
  manifest: transfers.Manifest,
  owner: String,
  name: String,
) -> BitArray {
  let assert Ok(entry) = find(manifest, owner, name)
  let assert Ok(#(bytes, _)) =
    list.zip(
      transfer_pair.exported_segments(source, id, manifest),
      manifest.entries,
    )
    |> list.find(fn(pair) { pair.1 == entry })
  bytes
}

fn find(
  manifest: transfers.Manifest,
  owner: String,
  name: String,
) -> Result(transfers.Entry, Nil) {
  list.find(manifest.entries, fn(entry) {
    entry.segment.owner == owner && entry.segment.name == name
  })
}

fn contains(haystack: BitArray, needle: BitArray) -> Bool {
  let size = bit_array.byte_size(needle)
  case haystack {
    <<>> -> False
    <<head:bytes-size(size), _:bits>> if head == needle -> True
    <<_, rest:bits>> -> contains(rest, needle)
    _ -> False
  }
}
