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
  Minted(
    key_id: String,
    user_name: String,
    display_name: String,
    expires_at: String,
  )
}

fn minted_decoder() -> decode.Decoder(Minted) {
  use key_id <- decode.optional_field("keyId", "", decode.string)
  use user_name <- decode.optional_field("userName", "", decode.string)
  use display_name <- decode.optional_field("displayName", "", decode.string)
  use expires_at <- decode.optional_field(
    "expiresAt",
    "",
    decode.one_of(decode.string, [decode.success("")]),
  )
  decode.success(Minted(key_id:, user_name:, display_name:, expires_at:))
}

pub fn os_home() -> String {
  albedo_env.get("HOME")
}

/// a bad NEXUS_CLI overrides even a working nexus on PATH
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

pub type Held {
  Held(key: String, account: CliAccount)
}

/// rotating the key changes the cache key immediately
pub fn held() -> Result(Held, String) {
  let current = minted()
  case option.map(cache_key(current), memo.get(key_memo(), _)) {
    Some(Ok(key)) -> Ok(Held(key, account_of(current)))
    _ -> held_fresh()
  }
}

/// a login during export can pair the previous key with the new user
pub fn held_fresh() -> Result(Held, String) {
  read_held(2)
}

fn read_held(tries: Int) -> Result(Held, String) {
  let before = minted()
  use key <- result.try(export())
  let after = minted()
  case before == after, tries > 1 {
    True, _ -> {
      case cache_key(after) {
        Some(slot) -> memo.put_for(key_memo(), slot, key, cache_ms)
        None -> Nil
      }
      Ok(Held(key, account_of(after)))
    }
    False, True -> read_held(tries - 1)
    False, False -> Error("the nexus CLI key changed during export. try again")
  }
}

pub fn export_key() -> Result(String, String) {
  held() |> result.map(fn(held) { held.key })
}

fn export() -> Result(String, String) {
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
    True -> Ok(key)
    False -> Error("the nexus CLI has no stored key; run `nexus login`")
  }
}

/// no key id, no slot: two keys without an id can't be told apart.
fn cache_key(minted: Option(Minted)) -> Option(String) {
  case minted {
    Some(minted) ->
      case string.trim(minted.key_id) {
        "" -> None
        id -> Some(os_home() <> ":" <> id)
      }
    None -> None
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
  case held() {
    Error(_) -> None
    Ok(held) ->
      Some(key_accounts.literal(
        profile,
        held.account.identity,
        endpoint,
        held.key,
        held.account.label,
      ))
  }
}

pub type CliAccount {
  CliAccount(identity: String, user: String, label: String)
}

pub fn expires_at(user: String) -> Option(String) {
  case minted() {
    Some(minted) ->
      case string.trim(minted.user_name), string.trim(minted.expires_at) {
        "", _ | _, "" -> None
        holder, at if holder == user -> Some(at)
        _, _ -> None
      }
    None -> None
  }
}

/// rotating the key must not change the account id
fn account_of(minted: Option(Minted)) -> CliAccount {
  case minted {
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
