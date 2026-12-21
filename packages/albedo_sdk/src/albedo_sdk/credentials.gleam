//// Credential data recovery and its startup notification.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_env
import albedo_process/local
import albedo_process/lock as key_lock
import albedo_protect
import albedo_sdk/account_migration
import albedo_sdk/accounts
import albedo_sdk/credential_store.{type Object}
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/rotation
import albedo_sdk/settings_documents
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Legacy provider identity fingerprint: 16 lowercase hex characters of SHA-256.
/// Hashes the complete string, including empty input. Providers that treat an
/// absent secret as no identity must keep that policy at their call site.
pub fn fingerprint(value: String) -> String {
  digest.sha256(<<value:utf8>>)
  |> digest.hex
  |> scalars.take(16)
}

/// A named profile's credential-overlay settings. Missing profiles decode as
/// empty objects; malformed values and unreadable stores return an error.
pub fn profile(
  home: String,
  name: String,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  use value <- result.try(read_profile(home, name))
  decode.run(value, decoder)
  |> result.replace_error("Provider profile is invalid")
}

fn read_profile(home: String, name: String) -> Result(Dynamic, String) {
  credential_store.profile(home, name)
}

/// Moves secrets still kept in auth.json, mcp-credentials.json or config.json
/// into creds.json, the old files into backups/ with `stamp` in their names.
/// Then it upgrades saved profiles and keys to accounts, under the same lock.
/// Returns the files it moved secrets from.
pub fn migrate(home: String, stamp: String) -> Result(List(String), String) {
  credential_store.migrate(home, stamp, account_migration.run)
}

/// Every client can observe the filenames moved during this daemon's start.
pub fn migrated() -> List(String) {
  credential_store.migrated()
}

/// The string field `field` of a stored credential, or `""` when the field
/// is absent or holds something other than a string.
pub fn text(credential: Dynamic, field: String) -> String {
  decode.run(credential, decode.at([field], decode.string))
  |> result.unwrap("")
}

/// A string decoder that reads any non-string value as `""`. Pair it with
/// `decode.optional_field(name, "", lenient_text())` so stored credentials
/// written by older versions still decode.
pub fn lenient_text() -> decode.Decoder(String) {
  decode.one_of(decode.string, [decode.success("")])
}

/// Read-only discovery projections, not accounts selected for inference.
pub type Profile {
  Profile(name: String, provider: String, endpoint: String, key: String)
}

pub type Profiles {
  Profiles(active: String, entries: List(Profile))
}

pub type Key {
  Key(
    value: String,
    endpoint: Option(String),
    kind: String,
    selected: Bool,
    source: String,
    /// empty when unknown, and a cli key is then never matched by user.
    user: String,
  )
}

/// One credential-overlay config snapshot; malformed entries are not usable.
pub fn profiles(home: String) -> Profiles {
  case read_config(home) {
    Error(_) -> Profiles("", [])
    Ok(saved) -> {
      let active =
        decode.run(saved, decode.at(["active"], decode.string))
        |> result.unwrap("")
      let entries =
        decode.run(
          saved,
          decode.at(["providers"], decode.dict(decode.string, decode.dynamic)),
        )
        |> result.unwrap(dict.new())
        |> dict.to_list
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
        |> list.filter_map(fn(entry) {
          decode.run(entry.1, {
            use provider <- decode.optional_field(
              "extension",
              "openai",
              decode.string,
            )
            use endpoint <- decode.optional_field("baseUrl", "", decode.string)
            use key <- decode.optional_field("apiKey", "", decode.string)
            decode.success(Profile(entry.0, provider, endpoint, key))
          })
        })
      Profiles(active, entries)
    }
  }
}

/// Stored keys in file order. Does not select, remember, renew or mark them.
pub fn keys(home: String, store: String) -> List(Key) {
  saved_values(home, store)
  |> list.filter_map(fn(saved) {
    let kind =
      decode.run(saved, decode.at(["type"], decode.string)) |> result.unwrap("")
    let selected =
      decode.run(saved, decode.at(["selected"], decode.bool)) == Ok(True)
    let source =
      decode.run(saved, decode.at(["source"], decode.string))
      |> result.unwrap("")
    let user =
      decode.run(saved, decode.at(["userName"], decode.string))
      |> result.unwrap("")
      |> string.trim
    decode.run(saved, {
      use value <- decode.field("apiKey", decode.string)
      use endpoint <- decode.optional_field(
        "endpoint",
        None,
        decode.optional(decode.string),
      )
      decode.success(Key(value, endpoint, kind, selected, source, user))
    })
  })
  |> list.filter(fn(key) { key.value != "" })
}

/// A service-owned credentials section, decoded without exposing native maps.
pub fn service(
  home: String,
  section: String,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  use saved <- result.try(
    read_store(home <> "/creds.json")
    |> result.replace_error("Credential store is unavailable"),
  )
  decode.run(saved, decode.at([section], decoder))
  |> result.replace_error("Service credential is invalid")
}

/// The `mcp` section of `creds.json`: each server's saved secrets. An absent
/// file has none.
pub fn mcp_secrets(home: String) -> Result(Dict(String, Dynamic), Dynamic) {
  credential_store.mcp(home) |> result.map_error(atom.to_dynamic)
}

/// The `mcp_editor` section of `creds.json`: the sign-ins of editor MCP
/// servers, by the hex SHA-256 of their workspace and canonical server URL.
/// An absent file has none.
pub fn mcp_editor_secrets(
  home: String,
) -> Result(Dict(String, Dynamic), Dynamic) {
  credential_store.mcp_editor(home) |> result.map_error(atom.to_dynamic)
}

/// The `creds.json` sections extensions may rewrite through `update_section`,
/// each named for the extension that owns it. Every other section, `accounts`
/// above all, belongs to the host's credential store. Add a section here when
/// an extension takes ownership of one.
const extension_sections = ["discord", "honcho", "mcp", "mcp_editor", "webhooks"]

/// Atomically read, change, and save one extension-owned section of
/// `creds.json` (`extension_sections`) under `home`'s settings lock. Unchanged
/// sections skip committing, and an empty result removes the section.
///
/// The lock is reentrant, so `change` may update other sections. The document
/// is read again before merging so those updates survive. A nested update to
/// a section whose update is already running is refused before its `change`
/// runs, so only the outer update writes that section, and an outer update
/// whose section changed underneath it fails rather than overwrite it.
pub fn update_section(
  home: String,
  section: String,
  change: fn(Dict(String, Dynamic)) -> Result(Dict(String, Dynamic), String),
) -> Result(Nil, String) {
  update_section_with(home, section, fn(current) {
    change(current) |> result.map(fn(next) { #(next, Nil) })
  })
}

/// Like `update_section`, returning an outcome produced with the committed
/// section. The outcome is returned only after the document write succeeds.
pub fn update_section_with(
  home: String,
  section: String,
  change: fn(Dict(String, Dynamic)) ->
    Result(#(Dict(String, Dynamic), a), String),
) -> Result(a, String) {
  use <- bool.guard(
    !list.contains(extension_sections, section),
    Error("credential section " <> section <> " is not extension-owned"),
  )
  let key = SectionUpdate(settings_store.directory(home), section)
  use <- bool.guard(
    updating(key),
    Error("credential section " <> section <> " is already being updated"),
  )
  settings_documents.with_lock(home, fn() {
    use <- marking(key)
    use #(_, current) <- result.try(read_section(home, section))
    use #(next, outcome) <- result.try(change(current))
    case next == current {
      True -> Ok(outcome)
      False -> {
        use #(document, latest) <- result.try(read_section(home, section))
        use <- bool.guard(
          latest != current,
          Error("credential section " <> section <> " changed during update"),
        )
        let updated = case dict.is_empty(next) {
          True -> dict.delete(document, section)
          False -> dict.insert(document, section, dyn(next))
        }
        use _ <- result.try(settings_documents.commit_group(
          home,
          dict.from_list([#("creds.json", dyn(updated))]),
        ))
        Ok(outcome)
      }
    }
  })
}

/// Atomically move an extension's legacy `section` of `creds.json` into a saved
/// account under `accounts.<section>`, removing the section in the same write.
/// `account` builds the account object from the legacy section. An existing
/// account list keeps its entries and gains the new one last. `section` must
/// be in `extension_sections`; extensions never write `accounts` directly.
pub fn promote_section(
  home: String,
  section: String,
  account: fn(Dict(String, Dynamic)) -> Result(Dict(String, Dynamic), String),
) -> Result(Nil, String) {
  use <- bool.guard(
    !list.contains(extension_sections, section),
    Error("credential section " <> section <> " is not extension-owned"),
  )
  use <- bool.guard(
    updating(SectionUpdate(settings_store.directory(home), section)),
    Error("credential section " <> section <> " is already being updated"),
  )
  settings_documents.with_lock(home, fn() {
    use #(_, legacy) <- result.try(read_section(home, section))
    use entry <- result.try(account(legacy))
    // The lock is reentrant, so `account` may have written other sections.
    // Read the document again so those writes survive, and refuse to merge
    // over a legacy section that changed underneath.
    use #(document, latest) <- result.try(read_section(home, section))
    use <- bool.guard(
      latest != legacy,
      Error("credential section " <> section <> " changed during promotion"),
    )
    use #(_, saved) <- result.try(read_section(home, "accounts"))
    let saved =
      dict.insert(saved, section, appended(dict.get(saved, section), entry))
    let updated =
      document
      |> dict.delete(section)
      |> dict.insert("accounts", dyn(saved))
    settings_documents.commit_group(
      home,
      dict.from_list([#("creds.json", dyn(updated))]),
    )
  })
}

// ---- staged secrets ---------------------------------------------------------

/// What a SQLite secret column holds once its secret lives in `creds.json`:
/// this prefix and the random name of one staged secret. An older build that
/// reads the column as the secret itself gets a value nobody knows, so it can
/// neither verify a signature nor log in with it.
const reference_prefix = "albedo-creds:"

/// A row's secret as SQLite stores it: the secret column's `value`, and
/// `marker`, a second column that holds a copy of the reference when the
/// secret column holds one. It holds a reference exactly when the two are
/// equal. A legacy
/// secret, even one that starts with `albedo-creds:`, has no marker; and an
/// older build that writes a new secret into the column leaves the marker
/// stale, so that secret is read as written too.
pub type SecretColumn {
  SecretColumn(value: String, marker: Option(String))
}

/// The staged secrets of one `creds.json` section: for each row ID, each
/// staged secret by name.
pub opaque type Staged {
  Staged(rows: Dict(String, Dict(String, String)))
}

/// No staged secrets, for callers that need none.
pub fn no_staged() -> Staged {
  Staged(dict.new())
}

/// Every staged secret of `section` under `home`. Entries that are not staged
/// secrets are skipped. Read it outside the writer, since `creds.json` is read
/// under the settings lock, and keep the `Result`: `resolve` needs it only
/// for a row that holds a reference.
pub fn staged(home: String, section: String) -> Result(Staged, String) {
  use rows <- result.map(read_section(home, section))
  Staged(dict.map_values(rows.1, fn(_, value) { staged_row(value) }))
}

fn staged_row(value: Dynamic) -> Dict(String, String) {
  let entry = decode.field("secret", decode.string, decode.success)
  case decode.run(value, decode.dict(decode.string, decode.dynamic)) {
    Error(_) -> dict.new()
    Ok(entries) ->
      dict.to_list(entries)
      |> list.filter_map(fn(pair) {
        decode.run(pair.1, entry)
        |> result.map(fn(found) { #(pair.0, found) })
        |> result.replace_error(Nil)
      })
      |> dict.from_list
  }
}

/// The name of the staged secret `stored` selects, when it holds a reference.
fn staged_name(stored: SecretColumn) -> Option(String) {
  use <- bool.guard(when: stored.marker != Some(stored.value), return: None)
  case string.split_once(stored.value, reference_prefix) {
    Ok(#("", name)) -> Some(name)
    _ -> None
  }
}

/// Whether `stored` holds a reference rather than a legacy secret.
pub fn is_reference(stored: SecretColumn) -> Bool {
  option.is_some(staged_name(stored))
}

/// The secret `stored` selects for row `id`. A legacy secret answers as
/// written without reading `staged`, so an unreadable `creds.json` stops only
/// rows that hold a reference. A reference whose secret is missing, as after
/// a move, answers `""`, which never verifies or logs in.
pub fn resolve(
  staged: Result(Staged, String),
  id: String,
  stored: SecretColumn,
) -> Result(String, String) {
  case staged_name(stored) {
    None -> Ok(stored.value)
    Some(name) -> {
      use staged <- result.map(staged)
      dict.get(staged.rows, id)
      |> result.try(dict.get(_, name))
      |> result.unwrap("")
    }
  }
}

/// Whether `stored` is a reference to a secret that `staged`, read
/// successfully, lacks for row `id`. A rotation that commits between reading
/// a row and reading `creds.json`, in either order, looks like this: the row
/// names the new secret before the file holds it, or the old one after its
/// cleanup. A row with no usable secret, as a moved one, always looks like
/// this. Read both again with `consistently` before treating it as missing.
pub fn misses(
  staged: Result(Staged, String),
  id: String,
  stored: SecretColumn,
) -> Bool {
  case staged_name(stored), staged {
    Some(name), Ok(staged) ->
      dict.get(staged.rows, id)
      |> result.try(dict.get(_, name))
      |> result.is_error
    _, _ -> False
  }
}

/// What one read of rows against the staged secrets answered.
pub type Read(a) {
  /// The answer.
  Answer(a)
  /// A row's reference named a secret the staged secrets lacked (`misses`):
  /// read both again. `otherwise` is the answer that treats it as missing,
  /// given once no rereads remain.
  Reread(otherwise: a)
}

/// How many times `consistently` reads rows and staged secrets again.
const rereads = 2

/// Reads `section`'s staged secrets, outside any writer since the file is
/// read under the settings lock, and runs `attempt` with them. `attempt`
/// reads the rows itself, after the file. While it answers `Reread`, both
/// are read again, up to `rereads` times, so a rotation that committed
/// between the two reads is not taken for a missing secret.
pub fn consistently(
  home: String,
  section: String,
  attempt: fn(Result(Staged, String)) -> Result(Read(a), e),
) -> Result(a, e) {
  attempt_consistently(fn() { staged(home, section) }, attempt, rereads)
}

@internal
pub fn attempt_consistently(
  read_staged: fn() -> Result(Staged, String),
  attempt: fn(Result(Staged, String)) -> Result(Read(a), e),
  left: Int,
) -> Result(a, e) {
  use read <- result.try(attempt(read_staged()))
  case read, left {
    Answer(answer), _ -> Ok(answer)
    Reread(otherwise), 0 -> Ok(otherwise)
    Reread(_), _ -> attempt_consistently(read_staged, attempt, left - 1)
  }
}

/// A reference that names no staged secret: a column value that yields no
/// secret here and an unknowable one to an older build. Store it, in the
/// column and its marker, where a row must have no usable secret, such as a
/// moved row.
pub fn unusable() -> String {
  reference_prefix <> ids.random_url(32)
}

/// Gives row `id` the secret `secret`. Under `home`'s settings lock, saves
/// the secret under a fresh name, runs `commit` with its reference, which the
/// caller stores in the row's column and marker, and then keeps only the
/// secret that reference names. A failed commit drops the new secret, and
/// the row keeps the one it had.
///
/// Every operation that stages a secret holds the lock from its stage to its
/// cleanup, and `sweep` takes the same lock, so neither a sweep nor another
/// operation's cleanup ever sees a secret staged but not yet committed. No
/// clock or grace period decides what stays. `commit` waits for the writer
/// while the lock is held, the order core configuration uses too, so no
/// writer callback may take the settings lock.
///
/// The operation runs in a process of its own, which holds the lock and
/// which the caller only waits for. A caller that stops, as a cancelled
/// request does, leaves it running: the write `commit` queued still runs,
/// and the lock stays held until the writer has answered, so no sweep drops
/// the secret that write selects. A crash between the stage and the commit
/// leaves the new secret for `sweep`.
pub fn replace(
  home: String,
  section: String,
  id: String,
  secret: String,
  commit: fn(String) -> Result(a, e),
  failed: fn(String) -> e,
) -> Result(a, e) {
  use <- bool.lazy_guard(settings_store.held(home), fn() {
    // The caller's own lock already outlives the commit, and an owner
    // process would wait on it.
    replace_held(home, section, id, secret, commit, failed)
  })
  let answer = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      process.send(
        answer,
        replace_held(home, section, id, secret, commit, failed),
      )
    })
  let monitor = process.monitor(owner)
  let outcome =
    process.new_selector()
    |> process.select(answer)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(failed("the secret operation stopped"))
    })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  outcome
}

fn replace_held(
  home: String,
  section: String,
  id: String,
  secret: String,
  commit: fn(String) -> Result(a, e),
  failed: fn(String) -> e,
) -> Result(a, e) {
  settings_store.lock(
    home,
    fn() {
      case stage(home, section, id, secret) {
        Error(reason) -> Error(failed(reason))
        Ok(reference) ->
          case commit(reference) {
            Ok(value) -> {
              // A failed cleanup leaves the old secret for `sweep`.
              let _cleaned = keep_only(home, section, id, reference)
              Ok(value)
            }
            Error(error) -> {
              let _cleaned = keep_only_except(home, section, id, reference)
              Error(error)
            }
          }
      }
    },
    fn(failure) {
      Error(
        failed(settings_store.reason(failure, busy: "settings store is busy")),
      )
    },
  )
}

/// Drops the secret `deleted` selected, after the commit that deleted row
/// `id` and answered the column it held. Only that secret goes: a row saved
/// under the same id after the delete, as a re-import is, keeps its own
/// secret even when this cleanup runs late. A failure, and any other secret
/// the row left, stay for `sweep`, which drops the secrets of missing rows.
pub fn forget(
  home: String,
  section: String,
  id: String,
  deleted: SecretColumn,
) -> Result(Nil, String) {
  case staged_name(deleted) {
    None -> Ok(Nil)
    Some(name) -> update_row(home, section, id, dict.delete(_, name))
  }
}

/// Saves `secret` for row `id` under a fresh name and answers its reference,
/// outside any operation. Production code uses `replace`, which holds the
/// settings lock until the reference is committed; this stands in for an
/// operation that crashed between the two writes.
@internal
pub fn stage(
  home: String,
  section: String,
  id: String,
  secret: String,
) -> Result(String, String) {
  let name = ids.random_url(24)
  let entry = dyn(dict.from_list([#("secret", dynamic.string(secret))]))
  use _ <- result.map(
    update_section(home, section, fn(rows) {
      let row = case dict.get(rows, id) {
        Ok(value) ->
          decode.run(value, decode.dict(decode.string, decode.dynamic))
          |> result.unwrap(dict.new())
        Error(Nil) -> dict.new()
      }
      Ok(dict.insert(rows, id, dyn(dict.insert(row, name, entry))))
    }),
  )
  reference_prefix <> name
}

/// Keeps row `id`'s secret that `reference` names and drops its others. The
/// caller holds the settings lock from the commit that stored `reference`, so
/// no other operation has a secret staged.
fn keep_only(
  home: String,
  section: String,
  id: String,
  reference: String,
) -> Result(Nil, String) {
  let name = staged_name(SecretColumn(reference, Some(reference)))
  update_row(home, section, id, fn(row) {
    dict.filter(row, fn(key, _) { Some(key) == name })
  })
}

/// Drops the secret `reference` names, after the commit that would have
/// selected it failed.
fn keep_only_except(
  home: String,
  section: String,
  id: String,
  reference: String,
) -> Result(Nil, String) {
  case staged_name(SecretColumn(reference, Some(reference))) {
    None -> Ok(Nil)
    Some(name) -> update_row(home, section, id, dict.delete(_, name))
  }
}

fn update_row(
  home: String,
  section: String,
  id: String,
  change: fn(Dict(String, Dynamic)) -> Dict(String, Dynamic),
) -> Result(Nil, String) {
  update_section(home, section, fn(rows) {
    case dict.get(rows, id) {
      Error(Nil) -> Ok(rows)
      Ok(value) -> {
        let kept =
          decode.run(value, decode.dict(decode.string, decode.dynamic))
          |> result.unwrap(dict.new())
          |> change
        Ok(case dict.is_empty(kept) {
          True -> dict.delete(rows, id)
          False -> dict.insert(rows, id, dyn(kept))
        })
      }
    }
  })
}

/// Drops the staged secrets of `section` that no row selects: those of rows
/// missing from `live` (each row ID with its stored secret), and those a
/// row's reference does not name. It recovers what a crash or a cascading
/// session delete left behind. It reads `live` and rewrites the section under
/// the settings lock that every `replace` holds until its cleanup, so a
/// secret staged but not yet committed is never in the file it reads. Row
/// IDs are never reused, so a missing row's secrets can never be selected
/// again.
pub fn sweep(
  home: String,
  section: String,
  live: fn() -> Result(Dict(String, SecretColumn), String),
) -> Result(Nil, String) {
  use <- settings_store.with_lock(home)
  use live <- result.try(live())
  update_section(home, section, fn(rows) {
    Ok(
      dict.fold(rows, dict.new(), fn(kept, id, value) {
        let active =
          dict.get(live, id) |> option.from_result |> option.then(staged_name)
        let row =
          decode.run(value, decode.dict(decode.string, decode.dynamic))
          |> result.unwrap(dict.new())
          |> dict.filter(fn(name, _) { Some(name) == active })
        case dict.is_empty(row) {
          True -> kept
          False -> dict.insert(kept, id, dyn(row))
        }
      }),
    )
  })
}

/// A saved account list with `entry` after the existing accounts. A single
/// saved object becomes a list, and an unreadable value is replaced.
fn appended(
  existing: Result(Dynamic, Nil),
  entry: Dict(String, Dynamic),
) -> Dynamic {
  case existing {
    Error(Nil) -> dyn(entry)
    Ok(existing) ->
      case decode.run(existing, decode.list(decode.dynamic)) {
        Ok([]) -> dyn(entry)
        Ok(entries) -> dynamic.list(list.append(entries, [dyn(entry)]))
        Error(_) ->
          case
            decode.run(existing, decode.dict(decode.string, decode.dynamic))
          {
            Ok(_) -> dynamic.list([existing, dyn(entry)])
            Error(_) -> dyn(entry)
          }
      }
  }
}

/// The process-dictionary key marking an `update_section` in progress.
type SectionUpdate {
  SectionUpdate(home: String, section: String)
}

fn section_key(key: SectionUpdate) -> local.Key(SectionUpdate, Bool) {
  local.key("albedo_sdk/credentials", key)
}

fn updating(key: SectionUpdate) -> Bool {
  local.get(section_key(key)) == Some(True)
}

fn marking(key: SectionUpdate, run: fn() -> a) -> a {
  local.with_value(section_key(key), True, run)
}

/// The whole `creds.json` document and its `section` object.
fn read_section(
  home: String,
  section: String,
) -> Result(#(Dict(String, Dynamic), Dict(String, Dynamic)), String) {
  use creds <- result.try(settings_documents.read(home, "creds.json"))
  use document <- result.try(
    decode.run(creds, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("invalid settings"),
  )
  use current <- result.try(settings_documents.object(creds, section))
  Ok(#(document, current))
}

fn read_config(home: String) -> Result(Dynamic, Nil) {
  credential_store.config(home)
  |> result.map(credential_store.to_dynamic)
  |> result.replace_error(Nil)
}

/// The store's saved credentials in file order, or none when creds.json
/// cannot be read.
fn saved_values(home: String, store: String) -> List(Dynamic) {
  albedo_protect.attempt(fn() {
    case credential_store.accounts(credential_store.path(home)) {
      Ok(accounts) ->
        credential_store.values(accounts, store)
        |> list.map(credential_store.to_dynamic)
      Error(_) -> []
    }
  })
  |> result.unwrap([])
}

fn read_store(path: String) -> Result(Dynamic, Nil) {
  settings_store.read_object(path)
  |> result.map(credential_store.to_dynamic)
  |> result.replace_error(Nil)
}

/// Where a snapshot came from: a saved account, a profile's inline key, or
/// an environment key. Each carries its account object as captured.
type NativeStored {
  SavedAccount(home: String, store: String, value: Object)
  InlineKey(home: String, store: String, profile: String, value: Object)
  EnvironmentKey(home: String, store: String, value: Object)
}

/// An immutable credential snapshot, not a revocation lease. Keep it only for
/// the operation consuming the credential; native storage remains authoritative.
pub opaque type Stored(a) {
  Stored(native: NativeStored, value: a, rotation: credential_store.Rotation)
}

/// Read the decoded value captured in this snapshot, without rereading storage.
/// The value may contain secrets and must not be included in diagnostics.
pub fn value(account: Stored(a)) -> a {
  account.value
}

/// Read saved accounts in `store` under the settings lock and decode each one.
/// Skip accounts the decoder rejects. A missing credential file returns an empty
/// list; an unreadable file or unavailable lock returns an error.
pub fn accounts(
  home: String,
  store: String,
  decoder: decode.Decoder(a),
) -> Result(List(Stored(a)), String) {
  use values <- result.map(stored_accounts(home, store))
  list.filter_map(values, fn(native) { snapshot(native, decoder) })
}

/// Mixed saved OAuth/key candidates plus environment keys. An inline profile
/// key takes precedence. Providers still own binding and candidate policy.
pub fn candidates(
  home: String,
  store: String,
  name: String,
  decoder: decode.Decoder(a),
  keys: KeyEnvironment,
) -> Result(List(Stored(a)), String) {
  use endpoint <- result.try(
    profile(home, name, {
      use endpoint <- decode.optional_field("baseUrl", "", decode.string)
      decode.success(endpoint)
    }),
  )
  candidates_at(home, store, name, endpoint, decoder, keys)
}

/// Read saved and environment candidates using an explicit endpoint.
/// An inline profile key takes precedence. Skip values the decoder rejects.
/// `keys` names the environment variables discovered as candidates.
/// This does not apply profile account binding or choose a session account.
pub fn candidates_at(
  home: String,
  store: String,
  profile: String,
  endpoint: String,
  decoder: decode.Decoder(a),
  keys: KeyEnvironment,
) -> Result(List(Stored(a)), String) {
  use values <- result.map(stored_candidates(
    home,
    store,
    profile,
    endpoint,
    keys,
  ))
  list.filter_map(values, fn(native) { snapshot(native, decoder) })
}

/// An inline profile key wins. Otherwise the saved accounts, then the
/// environment keys.
fn stored_candidates(
  home: String,
  store: String,
  profile: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(List(NativeStored), String) {
  settings_store.lock(
    home,
    fn() {
      use saved <- result.try(credential_store.profile(home, profile))
      let inline =
        credential_store.object(saved)
        |> result.try(credential_store.text(_, "apiKey"))
      case inline {
        Ok(key) if key != "" -> {
          let id = rotation.key_label(key)
          Ok([
            InlineKey(
              home,
              store,
              profile,
              dict.from_list([
                #("type", dyn("key")),
                #("apiKey", dyn(key)),
                #("endpoint", dyn(endpoint)),
                #("label", dyn(profile)),
                #("_albedo_account_id", dyn(id)),
                #("limitedUntil", dyn(accounts.noted(store, id))),
                #("limitedAt", dyn(accounts.noted_at(store, id))),
              ]),
            ),
          ])
        }
        _ -> {
          use saved <- result.map(stored_accounts(home, store))
          key_accounts.environment_values(home, store, endpoint, keys)
          |> list.map(EnvironmentKey(home, store, _))
          |> list.append(saved, _)
        }
      }
    },
    fn(failure) { Error(settings_store.reason(failure, busy: credential_busy)) },
  )
}

const credential_busy = "credential store is busy"

const unavailable = "Account is unavailable or changed"

const unreadable = "Stored credentials are unreadable"

fn snapshot(
  native: NativeStored,
  decoder: decode.Decoder(a),
) -> Result(Stored(a), String) {
  decode.run(stored_value(native), decoder)
  |> result.map(fn(value) { Stored(native, value, credential_store.Automatic) })
  |> result.replace_error("Stored credential is invalid")
}

/// Filter these snapshots through the named profile's account bindings.
/// Return an error when binding cannot be resolved. This does not renew
/// accounts. The snapshots carry the profile's rotation, which `order` keeps.
pub fn bound(
  home: String,
  profile: String,
  values: List(Stored(a)),
) -> Result(List(Stored(a)), String) {
  use #(bound, rotation) <- result.map(credential_store.binding(
    home,
    profile,
    list.map(values, fn(v) { native_value(v.native) }),
  ))
  list.filter_map(bound, fn(value) {
    list.find(values, fn(v) { native_value(v.native) == value })
    |> result.map(fn(v) { Stored(..v, rotation:) })
  })
}

/// Order snapshots by selection, session affinity, and cooldown for `meter`,
/// following the rotation `bound` gave them. `identity` supplies the
/// provider's identity for each decoded value. This does not remember a
/// choice or renew a token; limited accounts remain at the end, and accounts
/// that need sign-in are left out.
pub fn order(
  scope: String,
  values: List(Stored(a)),
  session: String,
  identity: fn(a) -> String,
  meter: Option(String),
) -> List(Stored(a)) {
  let rotation = case values {
    [first, ..] -> first.rotation
    [] -> credential_store.Automatic
  }
  accounts.arrange_by(
    rotation,
    scope,
    values,
    session,
    fn(v) { identity(v.value) },
    fn(v) { stored_value(v.native) },
    meter,
  )
}

/// Remember an identity for subsequent ordering, scoped by provider store
/// and session, for the daemon's lifetime: the session keeps this account
/// while it is ready. This does not edit saved selection.
pub fn remember(scope: String, session: String, identity: String) -> Nil {
  accounts.remember(scope, session, identity)
}

/// Whether this snapshot carries the saved `selected: true` flag.
pub fn selected(account: Stored(a)) -> Bool {
  stored_selected(account.native)
}

/// Read the snapshot's cooldown deadline in Unix milliseconds for `meter`.
/// This is a captured observation, not a new read of the account store.
pub fn until(account: Stored(a), meter: Option(String)) -> Int {
  stored_until(account.native, meter)
}

/// Whether rotation may send to this snapshot for `meter` at `now`: it is not
/// limited, or its limit is due for another try (`accounts.ready`).
pub fn ready(account: Stored(a), meter: Option(String), now: Int) -> Bool {
  accounts.ready(stored_value(account.native), meter, now)
}

/// Lift the limit this snapshot was selected under for `meter`, after a
/// request on it succeeded: the provider lifted the limit before the reset it
/// named. A snapshot that was not limited reads and writes nothing, and a
/// limit recorded since the snapshot, or a changed credential, stays.
pub fn lift(account: Stored(a), meter: Option(String)) -> Nil {
  let mark = accounts.mark_of(stored_value(account.native), meter)
  use <- bool.guard(when: mark.until <= albedo_clock.system_ms(), return: Nil)
  case account.native {
    SavedAccount(home, store, original) -> {
      let _lifted =
        accounts.lift_exact(
          credential_store.path(home),
          store,
          fn(current) {
            case credential_store.object(current) {
              Ok(current) -> same_material(original, current)
              Error(_) -> False
            }
          },
          mark,
          meter,
        )
      Nil
    }
    InlineKey(store:, value:, ..) | EnvironmentKey(store:, value:, ..) ->
      case credential_store.text(value, "_albedo_account_id") {
        Ok(id) -> accounts.lift_note(store, id, mark)
        Error(_) -> Nil
      }
  }
}

/// Read the snapshot's public account ID, or an empty string when absent.
/// This ID is separate from the provider identity used for renewal.
pub fn public_id(account: Stored(a)) -> String {
  stored_public_id(account.native)
}

/// Serializes renewals for the saved account. The callback must recheck
/// freshness and material before contacting the provider. Only encoded fields
/// are merged; unknown metadata and the stored list/object shape survive.
/// Only saved accounts are supported, not inline or environment candidates.
pub fn renew(
  account: Stored(a),
  decoder: decode.Decoder(a),
  identity: fn(a) -> String,
  encode_patch: fn(a) -> json.Json,
  update: fn(a) -> Result(a, String),
) -> Result(Stored(a), String) {
  use native <- result.try(
    stored_renew(
      account.native,
      fn(raw) {
        decode.run(raw, decoder)
        |> result.map(identity)
        |> result.replace_error("Stored credential is invalid")
      },
      fn(raw) {
        use current <- result.try(
          decode.run(raw, decoder)
          |> result.replace_error("Stored credential is invalid"),
        )
        use updated <- result.map(update(current))
        json.to_string(encode_patch(updated))
      },
    ),
  )
  snapshot(native, decoder)
}

/// Reread a saved account without acquiring the settings lock, for a renewal
/// busy fallback. Match both its public ID, when present, and `identity`.
/// Return an error if it changed or cannot be decoded. Only saved accounts
/// are supported, not inline profile keys or environment candidates.
pub fn reread(
  account: Stored(a),
  decoder: decode.Decoder(a),
  identity: fn(a) -> String,
) -> Result(Stored(a), String) {
  use native <- result.try(
    stored_reread(account.native, fn(raw) {
      decode.run(raw, decoder)
      |> result.map(identity)
      |> result.replace_error("Stored credential is invalid")
    }),
  )
  snapshot(native, decoder)
}

/// Record a cooldown until Unix milliseconds `until` for the exact credential
/// material captured by this snapshot. Saved accounts support per-meter marks;
/// inline and environment keys use marks kept for this daemon's lifetime.
/// A replaced or unavailable credential returns an error.
pub fn mark(
  account: Stored(a),
  until: Int,
  meter: Option(String),
) -> Result(Nil, String) {
  stored_mark(account.native, until, meter)
}

/// Set a matching saved account's expiry to zero under the settings lock.
/// Return an error if its credential material changed or storage is unavailable.
/// Inline and environment snapshots are unchanged and return success.
pub fn expire(account: Stored(a)) -> Result(Nil, String) {
  stored_expire(account.native)
}

/// Whether a token endpoint's answer to a refresh definitively refuses the
/// sign-in: a 401, or a 400 whose OAuth error is `invalid_grant` (RFC 6749
/// section 5.2: the refresh token is invalid, expired or revoked). Other
/// failures may pass, so they never mark an account.
pub fn refused(status: Int, body: BitArray) -> Bool {
  status == 401
  || status == 400
  && string.contains(
    bit_array.to_string(body) |> result.unwrap(""),
    "invalid_grant",
  )
}

/// Record that the provider definitively refused this saved sign-in (its
/// refresh token was rejected or the sign-in revoked), so selection skips it
/// and `/auth` reports it as needing sign-in. Signing in again replaces the
/// record and clears the mark. Only the captured material is marked: a
/// credential replaced or removed since is left alone, which succeeds, as
/// do inline and environment snapshots.
pub fn refuse(account: Stored(a)) -> Result(Nil, String) {
  case account.native {
    SavedAccount(home, store, original) ->
      settings_store.lock(
        home,
        fn() {
          case credential_store.accounts(credential_store.path(home)) {
            Error(_) -> Error(unreadable)
            Ok(data) ->
              case
                credential_store.values(data, store)
                |> list.filter(same_material(original, _))
              {
                [current, ..] ->
                  replace_current(
                    home,
                    store,
                    current,
                    dict.insert(current, "needsSignIn", dyn(True)),
                  )
                // Signed in again or removed since: nothing left to mark.
                [] -> Ok(Nil)
              }
          }
        },
        fn(failure) {
          Error(settings_store.reason(failure, busy: credential_busy))
        },
      )
    _ -> Ok(Nil)
  }
}

// ---- snapshots --------------------------------------------------------------

fn stored_accounts(
  home: String,
  store: String,
) -> Result(List(NativeStored), String) {
  settings_store.lock(
    home,
    fn() {
      case credential_store.accounts(credential_store.path(home)) {
        Ok(data) ->
          credential_store.values(data, store)
          |> list.map(SavedAccount(home, store, _))
          |> Ok
        Error(reason) ->
          case reason == atom.create("enoent") {
            True -> Ok([])
            False -> Error(unreadable)
          }
      }
    },
    fn(failure) { Error(settings_store.reason(failure, busy: credential_busy)) },
  )
}

fn native_value(account: NativeStored) -> Object {
  case account {
    SavedAccount(value:, ..) -> value
    InlineKey(value:, ..) -> value
    EnvironmentKey(value:, ..) -> value
  }
}

fn stored_value(account: NativeStored) -> Dynamic {
  dyn(native_value(account))
}

fn stored_selected(account: NativeStored) -> Bool {
  credential_store.flag(native_value(account), "selected")
}

fn stored_until(account: NativeStored, meter: Option(String)) -> Int {
  accounts.until_of(stored_value(account), meter)
}

fn stored_public_id(account: NativeStored) -> String {
  credential_store.text(native_value(account), "_albedo_account_id")
  |> result.unwrap("")
}

/// Read-only busy fallback. This does not acquire the lock again.
fn stored_reread(
  account: NativeStored,
  identity: fn(Dynamic) -> Result(String, String),
) -> Result(NativeStored, String) {
  case account {
    SavedAccount(home, store, _) ->
      case credential_store.accounts(credential_store.path(home)) {
        Ok(data) ->
          locate(account, credential_store.values(data, store), identity)
          |> result.map(SavedAccount(home, store, _))
        Error(_) -> Error(unreadable)
      }
    InlineKey(..) | EnvironmentKey(..) -> Error(unavailable)
  }
}

/// The saved value with the snapshot's public ID, when it has one, and its
/// provider identity.
fn locate(
  snapshot: NativeStored,
  values: List(Object),
  identity: fn(Dynamic) -> Result(String, String),
) -> Result(Object, String) {
  let expected = identity(stored_value(snapshot))
  let id = stored_public_id(snapshot)
  let matches =
    list.filter(values, fn(value) {
      {
        id == ""
        || { dict.get(value, "_albedo_account_id") |> result.unwrap(dyn("")) }
        == dyn(id)
      }
      && identity(dyn(value)) == expected
    })
  case expected, matches {
    Ok(_), [current, ..] -> Ok(current)
    _, _ -> Error("credential changed during refresh")
  }
}

fn stored_renew(
  account: NativeStored,
  identity: fn(Dynamic) -> Result(String, String),
  update: fn(Dynamic) -> Result(String, String),
) -> Result(NativeStored, String) {
  case account {
    SavedAccount(home, store, _) -> {
      use <- bool.guard(settings_store.held(home), Error(credential_busy))
      use provider_identity <- result.try(identity(stored_value(account)))
      let account_id = case stored_public_id(account) {
        "" -> provider_identity
        id -> id
      }
      let key = #(
        "credential renewal",
        settings_store.directory(home),
        store,
        account_id,
      )
      key_lock.hold(key, key_lock.Within(20_000), fn() {
        use reread <- result.try(
          renewal_lock(home, fn() { stored_reread(account, identity) }),
        )
        renew_current(home, store, reread, identity, update, 2)
      })
      |> result.replace_error(credential_busy)
      |> result.flatten
    }
    InlineKey(..) | EnvironmentKey(..) -> Error(unavailable)
  }
}

fn renewal_lock(
  home: String,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  settings_store.lock(home, run, fn(failure) {
    Error(settings_store.reason(failure, busy: credential_busy))
  })
}

fn renew_current(
  home: String,
  store: String,
  snapshot: NativeStored,
  identity: fn(Dynamic) -> Result(String, String),
  update: fn(Dynamic) -> Result(String, String),
  retries: Int,
) -> Result(NativeStored, String) {
  let current = native_value(snapshot)
  use encoded <- result.try(update(dyn(current)))
  use patch <- result.try(
    json.parse(encoded, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("Credential patch is invalid"),
  )
  use outcome <- result.try(
    renewal_lock(home, fn() {
      commit_renewed(home, store, snapshot, current, patch, identity)
    }),
  )
  case outcome {
    Ok(saved) -> Ok(saved)
    Error(latest) if retries > 0 ->
      renew_current(home, store, latest, identity, update, retries - 1)
    Error(_) -> Error("credential changed during refresh")
  }
}

fn commit_renewed(
  home: String,
  store: String,
  snapshot: NativeStored,
  current: Object,
  patch: Object,
  identity: fn(Dynamic) -> Result(String, String),
) -> Result(Result(NativeStored, NativeStored), String) {
  use reread <- result.try(stored_reread(snapshot, identity))
  let latest = native_value(reread)
  use <- bool.guard(
    when: !same_material(current, latest),
    return: Ok(Error(reread)),
  )
  let updated = dict.merge(latest, patch)
  let same_id =
    dict.get(latest, "_albedo_account_id")
    == dict.get(updated, "_albedo_account_id")
  case same_id, identity(dyn(updated)) {
    True, Ok(_) -> {
      use _ <- result.map(replace_current(home, store, latest, updated))
      Ok(SavedAccount(home, store, updated))
    }
    _, _ -> Error("Credential patch is invalid")
  }
}

/// Reread after the callback as it may call another operation reentrantly.
/// Never recreate a row removed or replaced during that operation.
fn replace_current(
  home: String,
  store: String,
  current: Object,
  updated: Object,
) -> Result(Nil, String) {
  let path = credential_store.path(home)
  use data <- result.try(
    credential_store.accounts(path) |> result.replace_error(unreadable),
  )
  let #(all, single) = stored_store_entries(dict.get(data, store))
  use <- bool.guard(
    when: !list.contains(all, dyn(current)),
    return: Error("Account is unavailable or changed"),
  )
  use <- bool.guard(when: current == updated, return: Ok(Nil))
  let replaced =
    list.map(all, fn(value) {
      case value == dyn(current) {
        True -> dyn(updated)
        False -> value
      }
    })
  let kept = case single, replaced {
    True, [one, ..] -> one
    _, _ -> dyn(replaced)
  }
  credential_store.put_accounts(path, dict.insert(data, store, kept))
  |> result.replace_error("could not persist refreshed credential")
}

fn stored_store_entries(
  stored: Result(Dynamic, Nil),
) -> #(List(Dynamic), Bool) {
  case stored {
    Error(_) -> #([], False)
    Ok(original) ->
      case decode.run(original, decode.list(decode.dynamic)) {
        Ok(all) -> #(all, False)
        Error(_) -> #([original], True)
      }
  }
}

/// Metadata may change after selection, but identity and consumed material
/// may not. This guard does not accept a newly refreshed token for an old
/// attempt.
fn same_material(original: Object, current: Object) -> Bool {
  let fields = [
    "_albedo_account_id",
    "type",
    "accountId",
    "accountUserId",
    "email",
    "access",
    "refresh",
    "apiKey",
    "token",
    "endpoint",
    "projectId",
    "orgId",
    "server",
    "endpointsApi",
  ]
  dict.take(original, fields) == dict.take(current, fields)
}

fn stored_mark(
  account: NativeStored,
  until: Int,
  meter: Option(String),
) -> Result(Nil, String) {
  case account {
    EnvironmentKey(_, store, original) ->
      case credential_store.text(original, "_albedo_account_id") {
        Ok("env:" <> variable) ->
          case albedo_env.lookup(variable) {
            Some(value) -> note_exact(store, original, dyn(value), until)
            None -> Error(unavailable)
          }
        _ -> Error(unavailable)
      }
    InlineKey(home, store, profile, original) ->
      settings_store.lock(
        home,
        fn() {
          use current <- result.try(credential_store.profile(home, profile))
          case credential_store.object(current) {
            Ok(current) ->
              note_exact(
                store,
                original,
                dict.get(current, "apiKey") |> result.unwrap(dyn("")),
                until,
              )
            Error(_) -> Error(unavailable)
          }
        },
        fn(failure) {
          Error(settings_store.reason(failure, busy: credential_busy))
        },
      )
    SavedAccount(home, store, original) ->
      accounts.mark_exact(
        credential_store.path(home),
        store,
        fn(current) {
          case credential_store.object(current) {
            Ok(current) -> same_material(original, current)
            Error(_) -> False
          }
        },
        until,
        meter,
      )
      |> result.replace(Nil)
  }
}

fn note_exact(
  store: String,
  original: Object,
  current: Dynamic,
  until: Int,
) -> Result(Nil, String) {
  use <- bool.guard(
    when: Ok(current) != dict.get(original, "apiKey"),
    return: Error(unavailable),
  )
  case credential_store.text(original, "_albedo_account_id") {
    Ok(id) -> {
      accounts.note(store, id, until)
      Ok(Nil)
    }
    Error(_) -> Error(unavailable)
  }
}

fn stored_expire(account: NativeStored) -> Result(Nil, String) {
  case account {
    SavedAccount(home, store, original) ->
      settings_store.lock(
        home,
        fn() {
          case credential_store.accounts(credential_store.path(home)) {
            Error(_) -> Error(unreadable)
            Ok(data) ->
              case
                credential_store.values(data, store)
                |> list.filter(same_material(original, _))
              {
                [current, ..] ->
                  replace_current(
                    home,
                    store,
                    current,
                    dict.insert(current, "expires", dyn(0)),
                  )
                [] -> Error(unavailable)
              }
          }
        },
        fn(failure) {
          Error(settings_store.reason(failure, busy: credential_busy))
        },
      )
    _ -> Ok(Nil)
  }
}

fn dyn(value: a) -> Dynamic {
  credential_store.to_dynamic(value)
}
