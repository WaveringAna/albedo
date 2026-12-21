//// creds.json, the one file holding every secret albedo keeps, and the
//// storage helpers around it: private atomic writes and the credential
//// sections. Mutations use the shared per-home settings lock.
////
//// Sections: `accounts` holds OAuth accounts and keys by provider store key,
//// one object or a list. `providers` holds a profile's apiKey by profile
//// name. `mcp` holds an MCP server's bearerToken, headers and env by server
//// name.
////
//// Reads go through `settings_store.read_object`, whose errors are the native
//// reasons: `enoent` and other POSIX atoms, `invalid` for content that is not
//// the expected JSON, and `busy` when the settings lock stays held.

import albedo_bytes/term
import albedo_bytes/term_codec
import albedo_bytes/text as native_text
import albedo_clock
import albedo_file
import albedo_file/info as file_info
import albedo_json
import albedo_process/pinned
import albedo_protect
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/result

/// A JSON object as the native codec reads and writes it.
pub type Object =
  Dict(String, Dynamic)

/// `$home/creds.json`.
pub fn path(home: String) -> String {
  albedo_file.join(home, "creds.json")
}

fn config_path(home: String) -> String {
  albedo_file.join(home, "config.json")
}

// ---- files ------------------------------------------------------------------

/// Replace a file with `data`, readable only by its owner, synced before it
/// is renamed into place. `data` is written as is when it is a binary, and
/// encoded as JSON otherwise. An error is the file module's reason, such as
/// `enospc`, or `invalid` when `data` cannot be JSON-encoded.
pub fn write(path: String, data: Dynamic) -> Result(Nil, Dynamic) {
  let encoded = case term_codec.binary(data) {
    Ok(bytes) -> Ok(bytes)
    Error(Nil) ->
      albedo_protect.attempt(fn() {
        bit_array.from_string(albedo_json.encode(data))
      })
      |> result.replace_error(atom.to_dynamic(atom.create("invalid")))
  }
  use bytes <- result.try(encoded)
  albedo_file.write_private(text_path(path), bytes)
  |> result.map_error(fn(error) { atom.to_dynamic(error.reason) })
}

/// Whether a regular file is missing or older than `max_age_ms`.
pub fn stale(path: String, max_age_ms: Int) -> Bool {
  case file_info.read(text_path(path)) {
    Ok(info) if info.kind == file_info.Regular ->
      !{ albedo_clock.system_ms() - info.mtime * 1000 < max_age_ms }
    _ -> True
  }
}

// ---- sections ---------------------------------------------------------------

/// The saved accounts by store key. A creds.json not yet written is
/// `enoent`.
pub fn accounts(path: String) -> Result(Object, Atom) {
  section(path, "accounts")
}

/// Replace the saved accounts. The caller holds the settings lock.
pub fn put_accounts(path: String, accounts: Object) -> Result(Nil, Dynamic) {
  put_section(path, "accounts", accounts)
}

fn section(path: String, name: String) -> Result(Object, Atom) {
  use document <- result.try(settings_store.read_object(path))
  case dict.get(document, name) {
    Error(_) -> Ok(dict.new())
    Ok(found) -> object(found) |> result.replace_error(atom.create("invalid"))
  }
}

/// Rewrites one section, keeping the others as they stand. An empty section
/// is dropped. An unreadable file is left alone rather than replaced.
fn put_section(
  path: String,
  name: String,
  section: Object,
) -> Result(Nil, Dynamic) {
  let current = case settings_store.read_object(path) {
    Ok(document) -> Ok(document)
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Ok(dict.new())
        False -> Error(Nil)
      }
  }
  case current {
    Ok(found) ->
      case dict.is_empty(section) {
        True -> write(path, to_dynamic(dict.delete(found, name)))
        False ->
          write(path, to_dynamic(dict.insert(found, name, to_dynamic(section))))
      }
    Error(_) -> Error(atom.to_dynamic(atom.create("invalid")))
  }
}

/// Every profile's saved apiKey, by profile name.
fn provider_keys(home: String) -> Dict(String, String) {
  case section(path(home), "providers") {
    Ok(profiles) -> keys(profiles)
    Error(_) -> dict.new()
  }
}

/// The nonempty apiKey of every profile that has one.
fn keys(profiles: Object) -> Dict(String, String) {
  dict.to_list(profiles)
  |> list.filter_map(fn(entry) {
    use profile <- result.try(object(entry.1))
    case text(profile, "apiKey") {
      Ok(key) if key != "" -> Ok(#(entry.0, key))
      _ -> Error(Nil)
    }
  })
  |> dict.from_list
}

/// Every MCP server's secrets, by server name. A missing creds.json has
/// none.
pub fn mcp(home: String) -> Result(Object, Atom) {
  objects(home, "mcp")
}

/// Every editor MCP server's sign-in, by the hex SHA-256 of its workspace and
/// canonical server URL. A missing creds.json has none.
pub fn mcp_editor(home: String) -> Result(Object, Atom) {
  objects(home, "mcp_editor")
}

/// The object members of one creds.json section. A missing creds.json has
/// none.
fn objects(home: String, name: String) -> Result(Object, Atom) {
  case section(path(home), name) {
    Ok(servers) -> Ok(dict.filter(servers, fn(_, secret) { is_object(secret) }))
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Ok(dict.new())
        False -> Error(reason)
      }
  }
}

/// config.json with each profile's saved apiKey filled in, read under the
/// settings lock. A key still written in config.json is a hand edit newer
/// than the saved one, so it wins until the next boot moves it.
pub fn config(home: String) -> Result(Object, Atom) {
  settings_store.lock(home, fn() { config_locked(home) }, fn(_) {
    Error(atom.create("busy"))
  })
}

fn config_locked(home: String) -> Result(Object, Atom) {
  use config <- result.map(settings_store.read_object(config_path(home)))
  case dict.get(config, "providers") |> result.try(object) {
    Ok(profiles) -> {
      let saved = provider_keys(home)
      let filled =
        dict.map_values(profiles, fn(name, profile) {
          with_key(profile, dict.get(saved, name) |> result.unwrap(""))
        })
      dict.insert(config, "providers", to_dynamic(filled))
    }
    Error(_) -> {
      let key = dict.get(provider_keys(home), "default") |> result.unwrap("")
      with_object_key(config, key)
    }
  }
}

fn with_key(profile: Dynamic, key: String) -> Dynamic {
  case object(profile) {
    Ok(fields) -> to_dynamic(with_object_key(fields, key))
    Error(_) -> profile
  }
}

fn with_object_key(fields: Object, key: String) -> Object {
  case text(fields, "apiKey"), key {
    Ok(saved), _ if saved != "" -> fields
    _, "" -> fields
    _, _ -> dict.insert(fields, "apiKey", to_dynamic(key))
  }
}

/// A named profile from the credential-filled config. A missing profile is
/// an empty object. Legacy flat configs have no named profile.
pub fn profile(home: String, name: String) -> Result(Dynamic, String) {
  case config(home) {
    Ok(config) ->
      case dict.get(config, "providers") |> result.try(object) {
        Ok(profiles) ->
          Ok(dict.get(profiles, name) |> result.unwrap(to_dynamic(dict.new())))
        Error(_) -> Ok(to_dynamic(dict.new()))
      }
    Error(_) -> Error("Provider profile is unavailable")
  }
}

/// How a profile uses its accounts. `Automatic` is a profile without an
/// `accountIds` list: a pin, or the provider's selected or first account.
/// The others are the list's saved `rotation`: `Failover` starts each new
/// session on the first ready account, `Spread` starts each new session on
/// the ready account assigned longest ago, and `First` uses only the first
/// account. A session keeps the account it was given until that account is
/// limited or needs sign-in.
pub type Rotation {
  Automatic
  Failover
  Spread
  First
}

/// The saved `rotation` field: `failover` when absent, null or unknown.
pub fn rotation(value: Dynamic) -> Rotation {
  case decode.run(value, decode.string) {
    Ok("spread") -> Spread
    Ok("first") -> First
    _ -> Failover
  }
}

/// The saved and wire name of a list rotation.
pub fn rotation_name(rotation: Rotation) -> String {
  case rotation {
    Spread -> "spread"
    First -> "first"
    Failover | Automatic -> "failover"
  }
}

/// Whether a saved sign-in can no longer be used until it is signed in
/// again: its renewal was refused (`needsSignIn`) or the provider suspended
/// it (`suspended`). Signing in again replaces the record and clears both.
pub fn needs_sign_in(value: Object) -> Bool {
  flag(value, "needsSignIn")
  || case dict.get(value, "suspended") |> result.try(object) {
    Ok(record) -> !dict.is_empty(record)
    Error(_) -> False
  }
}

/// `bound_values` with the profile's rotation. A `First` rotation binds only
/// the list's first account.
pub fn binding(
  home: String,
  profile: String,
  values: List(Object),
) -> Result(#(List(Object), Rotation), String) {
  case profile {
    "" -> Ok(#(values, Automatic))
    _ ->
      settings_store.lock(
        home,
        fn() {
          case config_locked(home) {
            Error(_) -> Error("Provider profile is unavailable")
            Ok(config) -> bind(config, profile, values)
          }
        },
        fn(failure) {
          Error(settings_store.reason(failure, busy: "Credential store is busy"))
        },
      )
  }
}

fn bind(
  config: Object,
  profile: String,
  values: List(Object),
) -> Result(#(List(Object), Rotation), String) {
  use saved <- result.try(profile_config(config, profile))
  let null = null()
  let id_of = fn(value: Object) { field(value, "_albedo_account_id") }
  let account_id = field(saved, "accountId")
  let account_ids = field(saved, "accountIds")
  let id_list = decode.run(account_ids, decode.list(decode.dynamic))
  let listed = rotation(field(saved, "rotation"))
  let unlisted = case id_list {
    Ok([]) -> True
    _ -> account_ids == null
  }
  case account_id == null, id_list, unlisted {
    True, Ok([first, ..] as ids), _ -> {
      let ids = case listed {
        First -> [first]
        _ -> ids
      }
      use selected <- result.map(listed_values(ids, values, id_of))
      #(selected, listed)
    }
    True, _, True ->
      case list.find(values, flag(_, "selected")), values {
        Ok(selected), _ -> Ok(#([selected], Automatic))
        Error(_), [first, ..] -> Ok(#([first], Automatic))
        Error(_), [] -> Ok(#([], Automatic))
      }
    False, _, True ->
      case decode.run(account_id, decode.string) {
        Ok(id) if id != "" ->
          case list.filter(values, fn(value) { id_of(value) == account_id }) {
            [] -> unavailable_account(account_id)
            selected -> Ok(#(selected, Automatic))
          }
        _ -> Error("Profile's selected account is invalid")
      }
    _, _, _ -> Error("Profile's selected account is invalid")
  }
}

fn profile_config(config: Object, profile: String) -> Result(Object, String) {
  case dict.get(config, "providers") {
    Ok(profiles) ->
      case object(profiles) {
        Ok(profiles) ->
          case dict.get(profiles, profile) {
            Ok(found) ->
              object(found)
              |> result.replace_error("provider configuration is invalid")
            Error(_) -> Ok(dict.new())
          }
        Error(_) -> Error("provider configuration is invalid")
      }
    Error(_) if profile == "default" -> Ok(config)
    Error(_) -> Ok(dict.new())
  }
}

/// The values a list names, in its order. A missing account fails unless
/// every missing one is an environment account.
fn listed_values(
  ids: List(Dynamic),
  values: List(Object),
  id_of: fn(Object) -> Dynamic,
) -> Result(List(Object), String) {
  let selected =
    list.flat_map(ids, fn(id) {
      list.filter(values, fn(value) { id_of(value) == id })
    })
  let missing =
    list.filter(ids, fn(id) {
      !list.any(selected, fn(value) { id_of(value) == id })
    })
  case selected, missing {
    [], [id, ..] -> unavailable_account(id)
    _, [] -> Ok(selected)
    _, _ ->
      case
        list.all(missing, fn(id) {
          case decode.run(id, decode.string) {
            Ok("env:" <> _) -> True
            _ -> False
          }
        })
      {
        True -> Ok(selected)
        False ->
          Error("Profile's selected accounts are unavailable; run /login")
      }
  }
}

fn unavailable_account(id: Dynamic) -> Result(a, String) {
  case decode.run(id, decode.string) {
    Ok("env:" <> variable) ->
      Error(variable <> " is not set in the daemon's environment")
    _ -> Error("Profile's selected account is unavailable; run /login")
  }
}

// ---- account lists ----------------------------------------------------------

/// The objects saved under `store`, in file order. A single object reads as
/// a list of one. Entries that are not objects are skipped.
pub fn values(accounts: Object, store: String) -> List(Object) {
  case dict.get(accounts, store) {
    Error(_) -> []
    Ok(saved) ->
      case decode.run(saved, decode.list(decode.dynamic)) {
        Ok(entries) -> list.filter_map(entries, object)
        Error(_) -> object(saved) |> result.map(list.wrap) |> result.unwrap([])
      }
  }
}

/// Replace the objects saved under `store`. None removes the key, one is
/// saved as a single object, and more are saved as a list.
pub fn put_values(
  accounts: Object,
  store: String,
  values: List(Object),
) -> Object {
  case values {
    [] -> dict.delete(accounts, store)
    [one] -> dict.insert(accounts, store, to_dynamic(one))
    _ -> dict.insert(accounts, store, to_dynamic(values))
  }
}

// ---- migration --------------------------------------------------------------

/// Moves every secret still kept elsewhere into creds.json: auth.json's
/// accounts, mcp-credentials.json's servers, and each config.json profile's
/// apiKey. creds.json is written before anything is removed, and the old
/// files go to backups/ with `stamp` in their names, so an interrupted run
/// loses nothing and the next boot finishes it. Then `then` runs under the
/// same lock: the caller passes the account migration, which reads what this
/// moved. Returns the files it moved secrets from.
pub fn migrate(
  home: String,
  stamp: String,
  then: fn(String) -> Result(Nil, String),
) -> Result(List(String), String) {
  let creds = path(home)
  settings_store.lock(
    albedo_file.dirname(creds),
    fn() {
      let moved = case settings_store.read_object(creds) {
        Ok(document) -> move_secrets(home, stamp, document)
        Error(reason) ->
          case reason == atom.create("enoent") {
            True -> move_secrets(home, stamp, dict.new())
            False -> Error("creds.json is unreadable; repair it first")
          }
      }
      use moved <- result.try(moved)
      use _ <- result.map(then(home))
      moved
    },
    fn(failure) {
      Error(settings_store.reason(failure, busy: "credential store is busy"))
    },
  )
}

fn move_secrets(
  home: String,
  stamp: String,
  document: Object,
) -> Result(List(String), String) {
  let legacy =
    [#("auth.json", "accounts"), #("mcp-credentials.json", "mcp")]
    |> list.filter_map(fn(entry) {
      let file = albedo_file.join(home, entry.0)
      settings_store.read_object(file)
      |> result.map(fn(found) { #(file, entry.1, found) })
    })
  let config =
    settings_store.read_object(config_path(home)) |> result.unwrap(dict.new())
  let saved_keys = config_keys(config)
  case legacy == [] && dict.is_empty(saved_keys) {
    True -> Ok([])
    False -> {
      let sections =
        list.map(legacy, fn(entry) {
          let #(_, section, found) = entry
          #(section, legacy_section(section, found))
        })
        |> list.append([
          #(
            "providers",
            dict.map_values(saved_keys, fn(_, key) {
              to_dynamic(dict.from_list([#("apiKey", to_dynamic(key))]))
            })
              |> to_dynamic,
          ),
        ])
      let merged = list.fold(sections, document, merge_section)
      case write(path(home), to_dynamic(merged)) {
        Ok(_) ->
          Ok(retire(
            home,
            stamp,
            list.map(legacy, fn(entry) { entry.0 }),
            config,
            saved_keys,
          ))
        Error(_) -> Error("could not write creds.json")
      }
    }
  }
}

fn legacy_section(section: String, found: Object) -> Dynamic {
  case section {
    "mcp" -> dict.get(found, "servers") |> result.unwrap(to_dynamic(dict.new()))
    _ -> to_dynamic(found)
  }
}

/// What the old file held wins over creds.json: it can only be newer.
fn merge_section(document: Object, entry: #(String, Dynamic)) -> Object {
  let #(name, found) = entry
  case object(found) {
    Ok(found) ->
      case dict.is_empty(found) {
        True -> document
        False -> {
          let current =
            dict.get(document, name)
            |> result.try(object)
            |> result.unwrap(dict.new())
          dict.insert(document, name, to_dynamic(dict.merge(current, found)))
        }
      }
    Error(_) -> document
  }
}

/// Startup owns the home and holds its mutation lock while moving secrets.
fn retire(
  home: String,
  stamp: String,
  files: List(String),
  config: Object,
  saved_keys: Dict(String, String),
) -> List(String) {
  let backups = albedo_file.join(home, "backups")
  let _created = albedo_file.ensure_directory(backups)
  let backup = fn(file) {
    albedo_file.join(
      backups,
      albedo_file.basename(file) <> "-before-creds-" <> stamp,
    )
  }
  let moved =
    list.filter_map(files, fn(file) {
      case move(file, backup(file)) {
        True -> Ok(albedo_file.basename(file))
        False -> Error(Nil)
      }
    })
  let stripped =
    !dict.is_empty(saved_keys)
    && strip_keys(home, config, backup("config.json"))
  let retired = case stripped {
    True -> list.append(moved, ["config.json"])
    False -> moved
  }
  pinned.put(migrated_store(), migrated_key, retired)
  retired
}

/// Each client can observe this daemon's migration. Dismissal is a saved UI
/// preference and does not destroy the native observation for other clients.
pub fn migrated() -> List(String) {
  pinned.get(migrated_store(), migrated_key) |> result.unwrap([])
}

const migrated_key = "migrated"

fn migrated_store() -> pinned.Pinned(List(String)) {
  pinned.new("albedo_sdk/credential_store")
}

fn move(file: String, to: String) -> Bool {
  case albedo_file.move(file, to) {
    Ok(Nil) -> seal(to)
    Error(_) -> False
  }
}

/// Clears every mode bit on a backup: even its owner must chmod it before
/// reading, so tools and agents running as the user never read the secrets
/// by accident. Deleting it needs only the folder, so rm -f still works.
fn seal(backup: String) -> Bool {
  let _sealed = albedo_file.change_mode(backup, 0)
  True
}

fn strip_keys(home: String, config: Object, backup: String) -> Bool {
  case albedo_file.copy(config_path(home), backup) {
    Ok(Nil) ->
      seal(backup)
      && write(config_path(home), to_dynamic(without_keys(config))) == Ok(Nil)
    Error(_) -> False
  }
}

fn config_keys(config: Object) -> Dict(String, String) {
  case dict.get(config, "providers") |> result.try(object) {
    Ok(profiles) -> keys(profiles)
    Error(_) ->
      case text(config, "apiKey") {
        Ok(key) if key != "" -> dict.from_list([#("default", key)])
        _ -> dict.new()
      }
  }
}

fn without_keys(config: Object) -> Object {
  case dict.get(config, "providers") |> result.try(object) {
    Ok(profiles) ->
      dict.map_values(profiles, fn(_, profile) {
        case object(profile) {
          Ok(fields) -> to_dynamic(dict.delete(fields, "apiKey"))
          Error(_) -> profile
        }
      })
      |> to_dynamic
      |> dict.insert(config, "providers", _)
    Error(_) -> dict.delete(config, "apiKey")
  }
}

// ---- values -----------------------------------------------------------------

/// `value` as an object, or an error when it is any other JSON value.
pub fn object(value: Dynamic) -> Result(Object, Nil) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(Nil)
}

fn is_object(value: Dynamic) -> Bool {
  result.is_ok(object(value))
}

/// The string field `field`, or an error when it is absent or not a string.
pub fn text(value: Object, field: String) -> Result(String, Nil) {
  dict.get(value, field)
  |> result.try(fn(found) {
    decode.run(found, decode.string) |> result.replace_error(Nil)
  })
}

/// Whether the field holds `true`.
pub fn flag(value: Object, field: String) -> Bool {
  case dict.get(value, field) {
    Ok(found) -> decode.run(found, decode.bool) == Ok(True)
    Error(_) -> False
  }
}

/// Whether the field is absent or holds JSON `null`.
pub fn missing(value: Object, field: String) -> Bool {
  case dict.get(value, field) {
    Error(_) -> True
    Ok(found) -> found == null()
  }
}

/// The field as dynamic data, `null` when absent.
pub fn field(value: Object, name: String) -> Dynamic {
  dict.get(value, name) |> result.unwrap(null())
}

/// JSON `null` as the native codec reads it.
pub fn null() -> Dynamic {
  settings_store.null()
}

/// Any value as dynamic data. Gleam dicts, strings, ints, bools and lists are
/// their JSON terms.
pub fn to_dynamic(value: a) -> Dynamic {
  term.to_dynamic(value)
}

// ---- natives ----------------------------------------------------------------

/// A path given as a binary or a character list, as a binary.
fn text_path(path: String) -> String {
  native_text.to_string(to_dynamic(path)) |> result.unwrap(path)
}
