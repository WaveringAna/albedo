//// The pairing grants, opt-in flag, and chosen addresses belong to one daemon
//// home.
//// The iroh lifecycle actor is the sole reader and writer of this file.

import albedo_file
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Browser {
  Browser(id: String, name: String, paired_at: Int, last_connected_at: Int)
}

pub type Grants {
  /// `web_url` and `relay` are `None` until the user chooses an address.
  /// `automatic_relay` is the relay the daemon chose itself, `None` until it
  /// chooses one. See `albedo/http/iroh/pairing.addresses`.
  Grants(
    enabled: Bool,
    browsers: Dict(String, Browser),
    revoked: List(String),
    web_url: Option(String),
    relay: Option(String),
    automatic_relay: Option(String),
    // An explicit pause also excludes visitors. A fresh home allows visitors
    // once it joins a mesh, without starting a permanent pairing service.
    mesh_paused: Bool,
  )
}

/// The automatic choice a file without the `automatic_relay` field holds.
/// Daemons before the automatic choice wrote no such field and always used
/// this relay when none was saved, so their paired apps keep it.
const earlier_automatic_relay = "https://use1-1.relay.n0.iroh.link/"

/// The version `encode` writes. Version 1 files may lack `automatic_relay`,
/// and the daemons before the automatic choice read only version 1, ignoring
/// that field: they would start the helper on `earlier_automatic_relay` under
/// apps paired through another relay. Writing version 2 makes them refuse the
/// file instead, so pairing stays off until the newer daemon runs again.
const version = 2

/// What `load` read.
pub type Loaded {
  /// `settled` is False when the grants came from a file. A save before the
  /// restart may have renamed that file into place and then failed to sync
  /// its directory, so a crash could still bring back the file before it
  /// until `sync` succeeds once.
  Loaded(grants: Grants, settled: Bool)
}

pub fn load(home: String) -> Result(Loaded, Nil) {
  use bytes <- result.try(albedo_file.read_optional(path(home)))
  case bytes {
    None ->
      Ok(Loaded(Grants(False, dict.new(), [], None, None, None, False), True))
    Some(bytes) -> {
      use content <- result.try(bit_array.to_string(bytes))
      decode(content) |> result.map(Loaded(_, False))
    }
  }
}

/// Why `save` failed.
pub type SaveError {
  /// The file still holds the grants saved before.
  NotSaved
  /// The file holds the new grants, but a crash could still bring back the
  /// old ones until `sync` succeeds.
  NotDurable
}

/// Replaces the file with `grants` so the change survives a crash once this
/// returns `Ok`. A revoke or a disable that came back after a power loss
/// would let a removed app connect again.
pub fn save(home: String, grants: Grants) -> Result(Nil, SaveError) {
  encode(grants)
  |> bit_array.from_string
  |> albedo_file.write_private_durable(path(home), _)
  |> result.map_error(fn(error) {
    case error {
      albedo_file.NotReplaced(_) -> NotSaved
      albedo_file.NotDurable(_) -> NotDurable
    }
  })
}

/// Makes a save that returned `NotDurable` durable.
pub fn sync(home: String) -> Result(Nil, Nil) {
  albedo_file.sync_parent(path(home)) |> result.replace_error(Nil)
}

/// The file's text for `grants`. `decode` reads it back.
pub fn encode(grants: Grants) -> String {
  json.object(
    list.flatten([
      [
        #("version", json.int(version)),
        #("enabled", json.bool(grants.enabled)),
        #("mesh_paused", json.bool(grants.mesh_paused)),
        #("browsers", json.array(dict.values(grants.browsers), browser_json)),
        #("revoked", json.array(grants.revoked, json.string)),
      ],
      chosen("web_url", grants.web_url),
      chosen("relay", grants.relay),
      // Always written, as null before a choice: version 2 requires it.
      [
        #("automatic_relay", json.nullable(grants.automatic_relay, json.string)),
      ],
    ]),
  )
  |> json.to_string
}

/// Read the file's text: version 2, which `encode` writes, or version 1,
/// which earlier daemons wrote. Any other version, or a missing or mistyped
/// field, is refused. Unknown fields are ignored. `automatic_relay` is null
/// before a choice. Version 2 requires it, and a version 1 file without it
/// reads as `earlier_automatic_relay`.
pub fn decode(content: String) -> Result(Grants, Nil) {
  json.parse(content, decoder()) |> result.replace_error(Nil)
}

fn chosen(key: String, value: Option(String)) -> List(#(String, json.Json)) {
  case value {
    Some(value) -> [#(key, json.string(value))]
    None -> []
  }
}

fn browser_json(browser: Browser) -> json.Json {
  json.object([
    #("id", json.string(browser.id)),
    #("name", json.string(browser.name)),
    #("paired_at", json.int(browser.paired_at)),
    #("last_connected_at", json.int(browser.last_connected_at)),
  ])
}

fn decoder() -> decode.Decoder(Grants) {
  use version <- decode.field("version", decode.int)
  use earlier <- decode.then(case version {
    1 -> decode.success(True)
    2 -> decode.success(False)
    _ -> decode.failure(False, "signer grant version 1 or 2")
  })
  use enabled <- decode.field("enabled", decode.bool)
  // A disabled file from before mesh introductions may record a pause.
  use mesh_paused <- decode.optional_field("mesh_paused", !enabled, decode.bool)
  use browsers <- decode.field("browsers", decode.list(browser_decoder()))
  use revoked <- decode.field("revoked", decode.list(decode.string))
  use web_url <- decode.optional_field(
    "web_url",
    None,
    decode.map(decode.string, Some),
  )
  use relay <- decode.optional_field(
    "relay",
    None,
    decode.map(decode.string, Some),
  )
  use automatic_relay <- decode.then(case earlier {
    True ->
      decode.optional_field(
        "automatic_relay",
        Some(earlier_automatic_relay),
        decode.optional(decode.string),
        decode.success,
      )
    False ->
      decode.field(
        "automatic_relay",
        decode.optional(decode.string),
        decode.success,
      )
  })
  decode.success(Grants(
    enabled,
    browsers
      |> list.map(fn(browser) { #(browser.id, browser) })
      |> dict.from_list,
    revoked,
    web_url,
    relay,
    automatic_relay,
    mesh_paused,
  ))
}

fn browser_decoder() -> decode.Decoder(Browser) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use paired_at <- decode.field("paired_at", decode.int)
  use last_connected_at <- decode.field("last_connected_at", decode.int)
  decode.success(Browser(id, name, paired_at, last_connected_at))
}

fn path(home: String) -> String {
  albedo_file.join(home, "iroh-grants.json")
}
