//// the key the nexus CLI stored, read through `nexus key export --stored-only`.
//// nothing here writes it.

import albedo_env
import albedo_file
import albedo_ports/subprocess
import albedo_process/memo
import albedo_sdk/key_accounts
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub const endpoint = "https://api.fireworks.ai/inference/v1"

const cache_ms = 60_000

pub type Minted {
  Minted(key_id: String, user_name: String, display_name: String)
}

fn minted_decoder() -> decode.Decoder(Minted) {
  use key_id <- decode.optional_field("keyId", "", decode.string)
  use user_name <- decode.optional_field("userName", "", decode.string)
  use display_name <- decode.optional_field("displayName", "", decode.string)
  decode.success(Minted(key_id:, user_name:, display_name:))
}

pub fn os_home() -> String {
  albedo_env.get("HOME")
}

/// if NEXUS_CLI is set but doesn't resolve, there's no fallback to PATH.
pub fn locate() -> Result(String, String) {
  case string.trim(albedo_env.get("NEXUS_CLI")) {
    "" -> locate_installed()
    chosen ->
      case subprocess.on_path(chosen) {
        Ok(path) -> Ok(path)
        Error(Nil) -> Error("NEXUS_CLI does not name an executable")
      }
  }
}

fn locate_installed() -> Result(String, String) {
  case subprocess.on_path("nexus") {
    Ok(path) -> Ok(path)
    Error(Nil) -> {
      let local = os_home() <> "/.local/bin/nexus"
      case albedo_file.read_prefix(local, 1) {
        Ok(_) -> Ok(local)
        Error(_) -> Error("the nexus CLI is not installed")
      }
    }
  }
}

pub fn minted() -> Option(Minted) {
  let path = os_home() <> "/.nexus/minted-key.json"
  albedo_file.read(path)
  |> result.replace_error(Nil)
  |> result.try(fn(bytes) {
    json.parse_bits(bytes, minted_decoder()) |> result.replace_error(Nil)
  })
  |> option.from_result
}

fn key_memo() -> memo.Memo(String) {
  memo.new("albedo_ext_nexus/cli-key", decode.string)
}

/// keyed by the minted key id: a rotated key is read at once.
pub fn export_key() -> Result(String, String) {
  case memo.get(key_memo(), cache_key()) {
    Ok(key) -> Ok(key)
    Error(_) -> export_key_fresh()
  }
}

pub fn export_key_fresh() -> Result(String, String) {
  use cli <- result.try(locate())
  let #(status, output) =
    subprocess.execute(
      cli,
      ["key", "export", "--stored-only"],
      None,
      Some(5000),
    )
  let key = string.trim(output)
  case status == 0 && valid_key(key) {
    True -> {
      memo.put_for(key_memo(), cache_key(), key, cache_ms)
      Ok(key)
    }
    False -> Error("the nexus CLI has no stored key; run `nexus login`")
  }
}

fn cache_key() -> String {
  case minted() {
    Some(minted) -> os_home() <> ":" <> minted.key_id
    None -> os_home() <> ":none"
  }
}

fn valid_key(key: String) -> Bool {
  string.starts_with(key, "fw_")
  && string.code_unit_size(key) > 10
  && string.code_unit_size(key) <= 512
  && !string.contains(key, " ")
  && !string.contains(key, "\n")
  && !string.contains(key, "\r")
}

pub fn account(
  profile: key_accounts.Profile,
  at endpoint: String,
) -> Option(key_accounts.Account) {
  case export_key() {
    Error(_) -> None
    Ok(key) -> {
      let account = cli_account()
      Some(key_accounts.literal(
        profile,
        account.identity,
        endpoint,
        key,
        account.label,
      ))
    }
  }
}

pub type CliAccount {
  CliAccount(identity: String, user: String, label: String)
}

/// the identity is the cli user, not the key. a rotated key keeps the account.
pub fn cli_account() -> CliAccount {
  case minted() {
    Some(minted) -> {
      let user = string.trim(minted.user_name)
      let name = string.trim(minted.display_name)
      CliAccount(
        identity: case user {
          "" -> "cli:nexus"
          user -> "cli:" <> user
        },
        user: user,
        label: case name {
          "" -> "nexus CLI"
          name -> name
        },
      )
    }
    None -> CliAccount(identity: "cli:nexus", user: "", label: "nexus CLI")
  }
}
