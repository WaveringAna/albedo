//// Session addresses use the same machine key as web windows. Names and
//// connection routes can change without retargeting a queued letter.

import albedo/platform/mesh/control
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn endpoint(id: String) -> Bool {
  string.code_unit_size(id) == 64
  && string.lowercase(id) == id
  && result.is_ok(bit_array.base16_decode(id))
}

pub fn qualify(id: String, session: String) -> String {
  id <> "~" <> session
}

pub fn split(text: String) -> Option(#(String, String)) {
  case string.split_once(text, "~") {
    Ok(#(id, session)) -> {
      use <- bool.guard(!endpoint(id), None)
      use <- bool.guard(!bare(session), None)
      Some(#(id, session))
    }
    Error(_) -> None
  }
}

// A wire ID holds 512 bytes including the endpoint and separator.
pub fn bare(session: String) -> Bool {
  session != ""
  && string.code_unit_size(session) <= 512 - 65
  && !string.contains(session, "~")
}

pub fn target(machine: String) -> String {
  "iroh://" <> machine <> "/"
}

pub type LookupError {
  Unavailable
  Unknown
}

pub fn describe(error: LookupError) -> String {
  case error {
    Unavailable -> "mesh controller unavailable"
    Unknown -> "unknown or revoked mesh machine"
  }
}

/// The other computer need not be online. Only the local controller must
/// confirm its membership; each dial checks membership again.
pub fn lookup(
  home: String,
  machine: String,
) -> Result(#(String, String), LookupError) {
  use bytes <- result.try(
    control.exchange(home, control.Machines)
    |> result.replace_error(Unavailable),
  )
  let peer = {
    use id <- decode.field("id", decode.string)
    use name <- decode.field("name", decode.string)
    decode.success(#(id, name))
  }
  let directory = {
    use local <- decode.subfield(["self", "id"], decode.string)
    use peers <- decode.field("peers", decode.list(peer))
    decode.success(#(local, peers))
  }
  use #(local, peers) <- result.try(
    json.parse_bits(bytes, directory)
    |> result.replace_error(Unavailable),
  )
  list.find(peers, fn(peer) { peer.0 == machine })
  |> result.map(fn(peer) { #(local, peer.1) })
  |> result.replace_error(Unknown)
}
