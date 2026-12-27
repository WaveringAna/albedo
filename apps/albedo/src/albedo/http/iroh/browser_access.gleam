//// The pairing actor advertises only its own durable signers. The controller
//// supplies a separate, short-lived set of signers from enrolled peers.

import albedo/platform/mesh/control
import albedo/records/storage/iroh_grants.{type Grants}
import albedo_clock
import albedo_env
import albedo_file
import albedo_process/within
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

pub opaque type Access {
  Access(
    online: Bool,
    visitors: Visitors,
    published: Option(Int),
    stopped: Bool,
  )
}

type Visitors {
  Visitors(expires: Int, signers: Set(String))
}

fn empty() -> Visitors {
  Visitors(0, set.new())
}

pub fn new() -> Access {
  Access(False, empty(), None, False)
}

/// A local pause that could not be saved lasts until another invitation
/// or a restart, just as it does for the local companion.
pub fn stop(access: Access) -> Access {
  Access(..access, visitors: empty(), stopped: True, published: None)
}

pub fn resume(access: Access) -> Access {
  Access(..access, stopped: False)
}

pub fn online(access: Access) -> Bool {
  access.online
}

pub fn visiting(access: Access, signer: String) -> Bool {
  access.visitors.expires > albedo_clock.system_seconds()
  && set.contains(access.visitors.signers, signer)
}

pub fn active(access: Access) -> Bool {
  access.visitors.expires > albedo_clock.system_seconds()
  && !set.is_empty(access.visitors.signers)
}

fn private_json(
  home: String,
  path: String,
  limit: Int,
  decoder: decode.Decoder(a),
) -> Result(a, Nil) {
  // Both paths are fixed private files. The controller replaces each in
  // one rename, so one descriptor reads a complete generation.
  let file = albedo_file.join(home, path)
  use <- bool.guard(!control.enabled(file), Error(Nil))
  use bytes <- result.try(
    albedo_file.read_prefix(file, limit + 1) |> result.replace_error(Nil),
  )
  use <- bool.guard(bit_array.byte_size(bytes) > limit, Error(Nil))
  use text <- result.try(bit_array.to_string(bytes))
  json.parse(text, decoder) |> result.replace_error(Nil)
}

fn networked(home: String) -> Bool {
  let setup = decode.dict(decode.string, decode.string)
  case private_json(home, "mesh/enabled", 4096, setup) {
    Error(_) -> False
    Ok(config) ->
      case dict.get(config, "relay") {
        Error(_) | Ok("") -> albedo_env.get("ALBEDO_IROH_RELAY") != "local"
        Ok(relay) -> string.starts_with(relay, "https://")
      }
  }
}

fn valid_id(id: String) -> Bool {
  string.code_unit_size(id) == 64
  && string.lowercase(id) == id
  && result.is_ok(bit_array.base16_decode(id))
}

fn decoder() -> decode.Decoder(Visitors) {
  use expires <- decode.field("expires", decode.int)
  use signers <- decode.field("signers", decode.list(decode.string))
  decode.success(Visitors(
    expires,
    set.from_list(list.filter(signers, valid_id)),
  ))
}

fn read(home: String, grants: Grants) -> Visitors {
  use <- bool.guard(grants.mesh_paused, empty())
  let now = albedo_clock.system_seconds()
  case private_json(home, "mesh/visitors.json", 1_048_576, decoder()) {
    Ok(Visitors(expires:, signers:)) if expires > now && expires <= now + 60 ->
      Visitors(expires, set.difference(signers, set.from_list(grants.revoked)))
    _ -> empty()
  }
}

pub fn refresh(
  home: String,
  access: Access,
  grants: Result(Grants, Nil),
) -> Access {
  let stopped = access.stopped
  let snapshot =
    within.run(250, fn() {
      use <- bool.guard(!networked(home), None)
      case grants, stopped {
        Ok(current), False -> Some(read(home, current))
        _, _ -> Some(empty())
      }
    })
  case snapshot {
    Ok(Some(visitors)) -> Access(..access, online: True, visitors:)
    _ -> {
      remove(home, access)
      Access(..new(), stopped: access.stopped)
    }
  }
}

fn remove(home: String, access: Access) -> Nil {
  use <- bool.guard(!access.online, Nil)
  albedo_file.delete(albedo_file.join(home, "mesh/browser.json"))
}

// The controller accepts at most 256 signers per issuer. Sending an empty
// listing withdraws earlier keys even when the current set is too large.
fn exported(current: Grants) -> #(Bool, List(String)) {
  use <- bool.guard(current.mesh_paused, #(False, []))
  use <- bool.guard(!current.enabled, #(True, []))
  use <- bool.guard(dict.size(current.browsers) > 256, #(False, []))
  let revoked = set.from_list(current.revoked)
  let ids =
    dict.keys(current.browsers)
    |> list.filter(fn(id) { valid_id(id) && !set.contains(revoked, id) })
  #(True, ids)
}

fn announcement(
  grants: Result(Grants, Nil),
  stopped: Bool,
  endpoint: Option(#(String, String)),
) -> BitArray {
  let #(enabled, signers) = case grants, stopped {
    Ok(current), False -> exported(current)
    _, _ -> #(False, [])
  }
  let endpoint = case enabled {
    True -> endpoint
    False -> None
  }
  control.browser_announcement(enabled, signers, endpoint)
  |> json.to_string
  |> bit_array.from_string
}

pub fn publish(
  home: String,
  access: Access,
  grants: Result(Grants, Nil),
  endpoint: Option(#(String, String)),
  changed: Bool,
) -> Access {
  use <- bool.guard(!access.online, access)
  let now = albedo_clock.monotonic_ms()
  case access.published {
    Some(previous) if !changed && now - previous < 5000 -> access
    _ -> {
      let path = albedo_file.join(home, "mesh/browser.json")
      let data = announcement(grants, access.stopped, endpoint)
      let _written =
        within.run(250, fn() {
          albedo_file.replace(path, data, sync: False, mode: Some(0o600))
        })
      Access(..access, published: Some(now))
    }
  }
}
