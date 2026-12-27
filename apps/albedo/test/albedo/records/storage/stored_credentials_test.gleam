//// Renewal callbacks can reenter storage; these tests check their write
//// postconditions without provider HTTP or background quota timing.

import albedo/support/scratch
import albedo_sdk/credentials
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/option.{None}
import gleam/string
import gleeunit/should

type Token {
  Token(identity: String, access: String, refresh: String, expires: Int)
}

fn decoder() -> decode.Decoder(Token) {
  use id <- decode.field("accountId", decode.string)
  use access <- decode.field("access", decode.string)
  use refresh <- decode.field("refresh", decode.string)
  use expires <- decode.field("expires", decode.int)
  decode.success(Token(id, access, refresh, expires))
}

fn patch(value: Token) -> json.Json {
  json.object([
    #("access", json.string(value.access)),
    #("refresh", json.string(value.refresh)),
    #("expires", json.int(value.expires)),
  ])
}

const original =
  "{\"accounts\":{\"test-oauth\":[{\"_albedo_account_id\":\"one\",\"accountId\":\"identity\",\"access\":\"old-access\",\"refresh\":\"old-refresh\",\"expires\":0,\"metadata\":{\"preserve\":true}}]},\"other\":true}"

fn setup() -> #(String, String, credentials.Stored(Token)) {
  let #(root, _, home) = scratch.fixture()
  let _ = scratch.write(home, "creds.json", original)
  let assert Ok([snapshot]) =
    credentials.accounts(home, "test-oauth", decoder())
  #(root, home, snapshot)
}

pub fn renewing_a_stale_snapshot_retains_current_tokens_and_metadata_test() -> Nil {
  let #(root, home, snapshot) = setup()
  let renew = fn() {
    credentials.renew(
      snapshot,
      decoder(),
      fn(v) { v.identity },
      patch,
      fn(current) {
        case current.expires > 0 {
          True -> Ok(current)
          False -> {
            Ok(
              Token(
                ..current,
                access: "new-access",
                refresh: "rotated-refresh",
                expires: 123,
              ),
            )
          }
        }
      },
    )
  }
  let assert Ok(first) = renew()
  let assert Ok(second) = renew()
  credentials.value(first) |> should.equal(credentials.value(second))
  credentials.value(second).refresh |> should.equal("rotated-refresh")
  let contents = scratch.read(home, "creds.json")
  string.contains(contents, "\"test-oauth\":[") |> should.be_true
  string.contains(contents, "\"preserve\":true") |> should.be_true
  string.contains(contents, "\"other\":true") |> should.be_true
  credentials.mark(snapshot, 1000, None) |> should.be_error
  credentials.expire(snapshot) |> should.be_error
  scratch.read(home, "creds.json") |> should.equal(contents)
  scratch.cleanup(root)
}

pub fn deleted_during_callback_cannot_be_resurrected_test() -> Nil {
  let #(root, home, snapshot) = setup()
  let removed = "{\"accounts\":{},\"other\":true}"
  credentials.renew(
    snapshot,
    decoder(),
    fn(v) { v.identity },
    patch,
    fn(current) {
      let _ = scratch.write(home, "creds.json", removed)
      Ok(Token(..current, access: "new-access"))
    },
  )
  |> should.be_error
  scratch.read(home, "creds.json") |> should.equal(removed)
  scratch.cleanup(root)
}

pub fn failed_exchange_preserves_the_entire_store_test() -> Nil {
  let #(root, home, snapshot) = setup()
  credentials.renew(snapshot, decoder(), fn(v) { v.identity }, patch, fn(_) {
    Error("exchange failed")
  })
  |> should.be_error
  scratch.read(home, "creds.json") |> should.equal(original)
  scratch.cleanup(root)
}

pub fn invalid_patch_is_rejected_before_persistence_test() -> Nil {
  let #(root, home, snapshot) = setup()
  let outcome =
    credentials.renew(
      snapshot,
      decoder(),
      fn(v) { v.identity },
      fn(_) { json.object([#("access", json.int(42))]) },
      Ok,
    )
  let after = scratch.read(home, "creds.json")
  scratch.cleanup(root)
  outcome |> should.be_error
  after |> should.equal(original)
}

pub fn failed_persistence_never_reports_a_renewed_token_test() -> Nil {
  let #(root, home, snapshot) = setup()
  // A readable credential in an unwritable directory isolates commit failure.
  readonly(home, True)
  let outcome =
    credentials.renew(
      snapshot,
      decoder(),
      fn(v) { v.identity },
      patch,
      fn(current) { Ok(Token(..current, access: "unsaved")) },
    )
  readonly(home, False)
  outcome |> should.be_error
  scratch.read(home, "creds.json") |> should.equal(original)
  scratch.cleanup(root)
}

fn readonly(home: String, enabled: Bool) -> Nil {
  let mode = case enabled {
    True -> 0o500
    False -> 0o700
  }
  assert change_mode(home, mode) == atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic
