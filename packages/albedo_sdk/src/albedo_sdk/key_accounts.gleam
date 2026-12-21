//// Typed snapshots of profile-bound key credentials. Rotation remains owned by
//// rotation.Pool; snapshots only select and record the account actually used.

import albedo_clock
import albedo_env
import albedo_model as types
import albedo_openai
import albedo_sdk/accounts
import albedo_sdk/credential_store
import albedo_sdk/extension
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles
import albedo_sdk/rotation
import albedo_sdk/settings_store
import albedo_sdk/token_count
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A saved profile's key accounts. `keys` is the runtime's key environment,
/// which names the environment variables discovered as accounts.
pub type Profile {
  Profile(home: String, store: String, name: String, keys: KeyEnvironment)
}

pub opaque type Account {
  Account(
    profile: Profile,
    native: NativeAccount,
    identity: String,
    endpoint: String,
    key: String,
    label: String,
  )
}

/// One request's credential snapshot and effective transport configuration.
pub type Connection {
  Connection(account: Account, client: albedo_openai.Client)
}

/// Key-backed rotation. Providers supply selection, client policy and the wire
/// send; the SDK keeps attribution, cooldowns and transport identity together.
pub fn pool(
  select: fn() -> Result(Account, String),
  connect: fn(Account) -> Result(albedo_openai.Client, String),
  stream: fn(
    albedo_openai.Client,
    types.Request,
    fn(types.Event) -> types.Control,
  ) -> Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  rotation.Pool(
    current: fn() {
      use account <- result.try(select())
      use client <- result.map(connect(account))
      Connection(account, client)
    },
    // A key's 429 always counts against it, as brief unless it says lasting.
    mark: fn(connection, limit) {
      mark_limited(connection.account, option.unwrap(limit.limit, types.Brief))
      |> rotation.mark_limit
    },
    same: fn(a, b) {
      a.client.base_url == b.client.base_url
      && a.client.api_key == b.client.api_key
    },
    stream: fn(connection, request, on_event) {
      stream(connection.client, request, on_event)
    },
    reject: fn(_) { Nil },
    succeeded: fn(connection) { lift(connection.account) },
  )
}

/// Uses the same snapshot for the stream and its displayed account label.
pub fn upstream(
  pool: rotation.Pool(Connection),
  first: Connection,
  explain: fn(types.Error) -> Option(String),
) -> extension.Upstream {
  rotation.upstream(
    first.client.base_url,
    first.client.protocol,
    pool,
    first,
    fn(_, error, summary) {
      case summary {
        Some(limit) if limit.next != "" ->
          Some(rotation.next_turn_message(
            "API key limit reached for "
              <> limit.account
              <> " until "
              <> limit.until,
            limit.next,
          ))
        _ -> explain(error)
      }
    },
    fn(connection) { label(connection.account) },
    types.any_images,
  )
}

/// The provider's count of a request, asked through the pool's current
/// connection: `endpoint` says where that connection's provider answers it
/// and `body` encodes the request as the endpoint takes it.
pub fn count(
  pool: rotation.Pool(Connection),
  endpoint: fn(albedo_openai.Client) -> token_count.Endpoint,
  body: fn(types.Request) -> Result(json.Json, types.Error),
) -> fn(types.Request) -> Result(Int, types.Error) {
  fn(request) {
    use connection <- result.try(
      pool.current() |> result.map_error(types.InvalidRequest),
    )
    use body <- result.try(body(request))
    token_count.ask(endpoint(connection.client), body)
  }
}

/// Selects the current connection before checking provider-owned Fast mode policy.
/// Selection failures are unknown support, not evidence that a mode is unavailable.
pub fn fast_mode(
  pool: rotation.Pool(Connection),
  selection_error_prefix prefix: String,
  inspect inspect: fn(Connection) -> extension.FastMode,
) -> extension.FastMode {
  case pool.current() {
    Error(reason) -> extension.FastUnknown(prefix <> reason)
    Ok(connection) -> inspect(connection)
  }
}

/// Resolve profile-bound key candidates as immutable snapshots, without
/// selecting one for a session. Configuration and decoding failures return errors.
pub fn resolve(profile: Profile) -> Result(List(Account), String) {
  use values <- result.try(resolve_native(
    profile.home,
    profile.store,
    profile.name,
    profile.keys,
  ))
  list.try_map(values, fn(value) { snapshot(profile, value) })
}

/// Resolve and order candidates for a session by the profile's rotation,
/// then remember the first account for the session. Return `None` when there are no candidates.
/// Limited accounts remain candidates after available accounts.
pub fn select(
  profile: Profile,
  session: String,
) -> Result(Option(Account), String) {
  use #(values, rotation) <- result.try(resolve_rotation(
    profile.home,
    profile.store,
    profile.name,
    profile.keys,
  ))
  case
    accounts.arrange_by(
      rotation,
      profile.store,
      values,
      session,
      native_identity,
      native_raw,
      None,
    )
  {
    [] -> Ok(None)
    [value, ..] -> {
      use account <- result.try(snapshot(profile, value))
      remember_native(profile.store, session, account.identity)
      Ok(Some(account))
    }
  }
}

/// Where selection can look when a provider has no explicit binding.
pub type Selection {
  ProfileOnly
  Fallback(environment: fn() -> Option(Account))
  Unbound(
    owns: fn(Account) -> Bool,
    environment: fn() -> Result(List(Account), String),
  )
}

/// Apply the provider's default source policy while retaining the shared key
/// snapshot, ordering, health and affinity rules.
pub fn select_with(
  profile: Profile,
  session: String,
  policy: Selection,
) -> Result(Option(Account), String) {
  case policy {
    ProfileOnly -> select(profile, session)
    Fallback(environment) -> {
      use selected <- result.map(select(profile, session))
      option.lazy_or(selected, environment)
    }
    Unbound(owns, environment) -> {
      use saved <- result.try(stored(profile))
      use automatic <- result.map(environment())
      choose_unbound(list.filter(saved, owns), automatic, session)
    }
  }
}

fn snapshot(
  profile: Profile,
  native: NativeAccount,
) -> Result(Account, String) {
  use fields <- result.try(fields(native))
  let #(identity, endpoint, key, label) = fields
  Ok(Account(profile, native, identity, endpoint, key, label))
}

/// Stored key snapshots for provider-owned candidate policy, without selection.
pub fn stored(profile: Profile) -> Result(List(Account), String) {
  use values <- result.try(stored_native(profile.home, profile.store))
  list.try_map(values, fn(value) { snapshot(profile, value) })
}

/// Choose for a session among a plain profile's candidates, one that names no
/// account: the saved keys the provider's endpoint policy accepts, then its
/// environment keys. The user's saved selection among them wins over the rest
/// of the saved keys, an account not rate limited wins over a limited one,
/// and a limit due for another try wins over the other limits. The chosen
/// account is remembered for the session, like `select`. `None` when there
/// are no candidates.
fn choose_unbound(
  saved: List(Account),
  environment: List(Account),
  session: String,
) -> Option(Account) {
  let saved = case list.filter(saved, selected) {
    [] -> saved
    chosen -> chosen
  }
  let candidates = list.append(saved, environment)
  let available = list.filter(candidates, fn(account) { !limited(account) })
  let due =
    list.filter(candidates, fn(account) {
      accounts.ready(native_raw(account.native), None, albedo_clock.system_ms())
    })
  case list.flatten([available, due, candidates]) {
    [] -> None
    [account, ..] -> {
      remember(account, session)
      Some(account)
    }
  }
}

/// Environment candidates retain catalog discovery and their original values.
pub fn environment_accounts(
  profile: Profile,
  endpoint: String,
) -> Result(List(Account), String) {
  let values =
    environment_accounts_native(
      profile.home,
      profile.store,
      endpoint,
      profile.keys,
    )
  list.try_map(values, fn(value) { snapshot(profile, value) })
}

/// Discovery reads the environment without acquiring session affinity.
pub fn environment_keys(
  home: String,
  store: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> List(String) {
  environment_accounts_native(home, store, endpoint, keys)
  |> list.filter_map(fn(value) {
    fields(value) |> result.map(fn(fields) { fields.2 })
  })
}

/// Whether this snapshot carries the user's saved selection flag.
fn selected(account: Account) -> Bool {
  selected_native(account.native)
}

/// The account's identity, the id a profile binds to.
pub fn identity(account: Account) -> String {
  account.identity
}

/// Where the credential came from: "cli", "env", "inline", or "" for a
/// signed-in account.
pub fn source(account: Account) -> String {
  credential_store.text(account.native, "source") |> result.unwrap("")
}

/// Whether the snapshot's captured cooldown is still active at the current
/// Unix millisecond time. This does not reread stored account metadata.
pub fn limited(account: Account) -> Bool {
  accounts.limited(native_raw(account.native), albedo_clock.system_ms())
}

/// Records provider-owned selection for the session, like select.
fn remember(account: Account, session: String) -> Nil {
  remember_native(account.profile.store, session, account.identity)
}

/// The endpoint captured with this account. Providers still apply their own
/// transport defaults and endpoint policy when constructing a client.
pub fn endpoint(account: Account) -> String {
  account.endpoint
}

/// The secret API key captured with this account. Do not expose it in logs
/// or use a later account selection to attribute this request.
pub fn key(account: Account) -> String {
  account.key
}

/// The display label captured with this account for request attribution.
fn label(account: Account) -> String {
  account.label
}

/// Record a brief or lasting cooldown for the exact snapshot used by a request.
/// Return the recorded limit, or an error if the credential changed or the
/// update failed. This does not select a replacement account.
pub fn mark_limited(
  account: Account,
  limit: types.Limit,
) -> Result(rotation.Limited, String) {
  use <- bool.guard(
    when: text_or(account.native, "source", "saved") == Ok("anonymous"),
    return: Error(unavailable),
  )
  let lasting = limit == types.Lasting
  mark_selected(
    account.profile.home,
    account.profile.store,
    account.profile.name,
    account.profile.keys,
    account.native,
    lasting,
  )
}

/// a provider CLI's key. the credential store never saves it.
pub fn literal(
  profile: Profile,
  identity: String,
  endpoint: String,
  key: String,
  label: String,
) -> Account {
  Account(
    profile: profile,
    native: dict.from_list([
      #("type", dyn("key")),
      #("apiKey", dyn(key)),
      #("endpoint", dyn(endpoint)),
      #("label", dyn(label)),
      #("_albedo_account_id", dyn(identity)),
      #("source", dyn("cli")),
      #("limitedUntil", dyn(accounts.noted(profile.store, identity))),
      #("limitedAt", dyn(accounts.noted_at(profile.store, identity))),
    ]),
    identity: identity,
    endpoint: endpoint,
    key: key,
    label: label,
  )
}

/// An unauthenticated snapshot for a profile endpoint that needs no API key.
/// It carries no secret or account label and is never persisted or marked in
/// the credential store.
pub fn anonymous(profile: Profile, endpoint: String) -> Account {
  Account(
    profile: profile,
    native: dict.from_list([
      #("type", dyn("key")),
      #("apiKey", dyn("")),
      #("endpoint", dyn(endpoint)),
      #("source", dyn("anonymous")),
    ]),
    identity: "",
    endpoint: endpoint,
    key: "",
    label: "",
  )
}

/// Lift the cooldown this snapshot was selected under, after a request on it
/// succeeded. A snapshot that was not limited reads and writes nothing, and a
/// cooldown recorded since, or a changed key, stays.
fn lift(account: Account) -> Nil {
  let mark = accounts.mark_of(native_raw(account.native), None)
  use <- bool.guard(when: mark.until <= albedo_clock.system_ms(), return: Nil)
  let store = account.profile.store
  case text_or(account.native, "source", "saved") {
    Ok("saved") -> {
      let _lifted =
        accounts.lift_exact(
          credential_store.path(account.profile.home),
          store,
          saved_hit(
            native_id(account.native),
            account.key,
            endpoint_of(account.native),
          ),
          mark,
          None,
        )
      Nil
    }
    _ -> accounts.lift_note(store, account.identity, mark)
  }
}

/// Capture one environment variable as a key account. Return `None` for an
/// absent, empty, or undecodable value. This does not remember session affinity.
pub fn environment(profile: Profile, variable: String) -> Option(Account) {
  case environment_native(profile.store, variable) {
    None -> None
    Some(value) ->
      case snapshot(profile, value) {
        Ok(account) -> Some(account)
        Error(_) -> None
      }
  }
}

// ---- saved and environment key accounts ------------------------------------
//
// A native account is its JSON object. Environment values are never
// persisted.

type NativeAccount =
  credential_store.Object

/// The extensions whose API keys are stored as accounts, so one key can be
/// pinned, rotated, or shared by several profiles. The client keeps its own
/// copy (cli/internal/tui/login_profile.go `keyAccountExtensions`). A provider
/// added here must be added there too, or /login writes its key into the
/// profile instead. A GitHub token is a key: pasting one stores it under
/// `github-copilot`, the store the extension reads beside GITHUB_TOKEN.
pub fn providers() -> List(String) {
  [
    "openai",
    "nexus",
    "anthropic-api",
    "opencode-go",
    "perplexity",
    "mistral",
    "github-copilot",
    "google-ai-studio",
  ]
}

/// The account's public identity: its saved `_albedo_account_id`, else the
/// label of its key. An error when neither is a string.
fn native_id(account: NativeAccount) -> Result(String, Nil) {
  case dict.get(account, "_albedo_account_id") {
    Ok(id) -> decode.run(id, decode.string) |> result.replace_error(Nil)
    Error(_) ->
      credential_store.text(account, "apiKey") |> result.map(rotation.key_label)
  }
}

fn native_identity(account: NativeAccount) -> String {
  native_id(account) |> result.unwrap("")
}

/// The account's string label, else its identity.
fn label_or_identity(account: NativeAccount) -> String {
  credential_store.text(account, "label")
  |> result.lazy_unwrap(fn() { native_identity(account) })
}

/// The environment key accounts for `store` at `endpoint`, in variable name
/// order. `keys` names the catalog variables for every store that does not
/// name its own. Variables that profiles reference by `env:` account ID are
/// included. Unset and empty variables are skipped.
pub fn environment_values(
  home: String,
  store: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> List(credential_store.Object) {
  let effective = case store, endpoint {
    "opencode-go", "" -> "https://opencode.ai/inference/go/v1"
    _, _ -> endpoint
  }
  let catalog = case store {
    "opencode-go" -> ["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"]
    // models.dev names no endpoint for Mistral, so its variable is not found
    // by endpoint.
    "mistral" -> ["MISTRAL_API_KEY"]
    _ -> key_environment.names(keys, home, effective)
  }
  list.append(catalog, referenced_environment(home, store, endpoint))
  |> unique_sorted
  |> list.filter_map(fn(variable) {
    case variable, albedo_env.lookup(variable) {
      "", _ -> Error(Nil)
      _, Some(value) if value != "" -> {
        let id = "env:" <> variable
        Ok(
          dict.from_list([
            #("type", dyn("key")),
            #("apiKey", dyn(value)),
            #("endpoint", dyn(effective)),
            #("label", dyn("$" <> variable)),
            #("_albedo_account_id", dyn(id)),
            #("source", dyn("env")),
            #("limitedUntil", dyn(accounts.noted(store, id))),
            #("limitedAt", dyn(accounts.noted_at(store, id))),
          ]),
        )
      }
      _, _ -> Error(Nil)
    }
  })
}

fn unique_sorted(values: List(String)) -> List(String) {
  values |> list.sort(string.compare) |> list.unique
}

/// Variables named by `env:` account IDs of profiles for this store and
/// endpoint.
fn referenced_environment(
  home: String,
  store: String,
  endpoint: String,
) -> List(String) {
  case credential_store.config(home) {
    Error(_) -> []
    Ok(config) -> {
      let saved = case dict.get(config, "providers") {
        Ok(profiles) ->
          case credential_store.object(profiles) {
            Ok(profiles) -> dict.values(profiles)
            Error(_) -> []
          }
        Error(_) -> [credential_store.to_dynamic(config)]
      }
      saved
      |> list.filter_map(credential_store.object)
      |> list.filter(fn(profile) {
        text_or(profile, "extension", profiles.default_extension()) == Ok(store)
        && text_or(profile, "baseUrl", "") == Ok(endpoint)
      })
      |> list.flat_map(profile_ids)
      |> list.filter_map(fn(id) {
        case id {
          "env:" <> variable if variable != "" -> Ok(variable)
          _ -> Error(Nil)
        }
      })
      |> unique_sorted
    }
  }
}

/// The string field, `default` when absent, and an error for another value.
fn text_or(
  value: credential_store.Object,
  field: String,
  default: String,
) -> Result(String, Nil) {
  case dict.get(value, field) {
    Error(_) -> Ok(default)
    Ok(found) -> decode.run(found, decode.string) |> result.replace_error(Nil)
  }
}

fn profile_ids(profile: credential_store.Object) -> List(String) {
  case credential_store.text(profile, "accountId") {
    Ok(id) -> [id]
    Error(_) ->
      dict.get(profile, "accountIds")
      |> result.try(fn(ids) {
        decode.run(ids, decode.list(decode.dynamic))
        |> result.replace_error(Nil)
      })
      |> result.unwrap([])
      |> list.filter_map(fn(id) { decode.run(id, decode.string) })
  }
}

/// The candidates a profile names: its inline key, else its bound saved and
/// environment keys, else the first environment key.
fn resolve_values(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
) -> Result(#(List(NativeAccount), credential_store.Rotation), String) {
  settings_store.lock(
    home,
    fn() { resolve_values_locked(home, store, profile, keys) },
    fn(failure) {
      Error(settings_store.reason(failure, busy: "Credential store is busy"))
    },
  )
}

fn resolve_values_locked(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
) -> Result(#(List(NativeAccount), credential_store.Rotation), String) {
  use config <- result.try(
    credential_store.config(home)
    |> result.replace_error("Provider profile is unavailable; run /login"),
  )
  use saved <- result.try(load_saved_profile(config, profile))
  let endpoint = text_or(saved, "baseUrl", "") |> result.unwrap("")
  let stored = case credential_store.accounts(credential_store.path(home)) {
    Ok(accounts) -> credential_store.values(accounts, store)
    Error(_) -> []
  }
  let saved_keys =
    list.filter(stored, fn(value) {
      credential_store.text(value, "type") == Ok("key")
    })
  let environment = environment_values(home, store, endpoint, keys)
  select_profile_values(
    home,
    store,
    profile,
    endpoint,
    saved,
    saved_keys,
    environment,
  )
}

fn load_saved_profile(
  config: credential_store.Object,
  profile: String,
) -> Result(credential_store.Object, String) {
  case dict.get(config, "providers") {
    Error(_) if profile == "default" -> Ok(config)
    Error(_) -> Ok(dict.new())
    Ok(profiles_raw) -> {
      use profiles <- result.try(
        credential_store.object(profiles_raw)
        |> result.replace_error("Provider configuration is invalid"),
      )
      case dict.get(profiles, profile) {
        Ok(found) ->
          credential_store.object(found)
          |> result.replace_error("Provider configuration is invalid")
        Error(_) -> Ok(dict.new())
      }
    }
  }
}

fn select_profile_values(
  home: String,
  store: String,
  profile: String,
  endpoint: String,
  saved: credential_store.Object,
  saved_keys: List(NativeAccount),
  environment: List(NativeAccount),
) -> Result(#(List(NativeAccount), credential_store.Rotation), String) {
  case credential_store.text(saved, "apiKey") {
    Ok(key) if key != "" -> {
      let id = rotation.key_label(key)
      Ok(#(
        [
          dict.from_list([
            #("type", dyn("key")),
            #("apiKey", dyn(key)),
            #("endpoint", dyn(endpoint)),
            #("label", dyn(profile)),
            #("source", dyn("inline")),
            #("_albedo_account_id", dyn(id)),
            #("limitedUntil", dyn(accounts.noted(store, id))),
            #("limitedAt", dyn(accounts.noted_at(store, id))),
          ]),
        ],
        credential_store.Automatic,
      ))
    }
    _ ->
      case
        credential_store.missing(saved, "accountId")
        && credential_store.missing(saved, "accountIds")
      {
        True -> Ok(#(list.take(environment, 1), credential_store.Automatic))
        False ->
          credential_store.binding(
            home,
            profile,
            list.append(saved_keys, environment),
          )
      }
  }
}

/// The accounts saved for `endpoint` or for no endpoint. An empty endpoint
/// keeps them all. Only a profile that names an account may send it
/// elsewhere.
pub fn at(
  endpoint: String,
  values: List(credential_store.Object),
) -> List(credential_store.Object) {
  case root(dyn(endpoint)) {
    "" -> values
    root_endpoint ->
      list.filter(values, fn(value) {
        let saved = root(credential_store.field(value, "endpoint"))
        saved == "" || saved == root_endpoint
      })
  }
}

/// A URL without trailing slashes, `""` for a value that is not a string.
fn root(url: Dynamic) -> String {
  case decode.run(url, decode.string) {
    Ok(url) -> trim_slashes(url)
    Error(_) -> ""
  }
}

fn trim_slashes(url: String) -> String {
  use <- bool.guard(when: !string.ends_with(url, "/"), return: url)
  trim_slashes(string.remove_suffix(url, "/"))
}

fn fields(
  account: NativeAccount,
) -> Result(#(String, String, String, String), String) {
  let invalid = "Account credential is invalid"
  use id <- result.try(native_id(account) |> result.replace_error(invalid))
  use endpoint <- result.try(
    text_or(account, "endpoint", "") |> result.replace_error(invalid),
  )
  use key <- result.try(
    credential_store.text(account, "apiKey") |> result.replace_error(invalid),
  )
  use label <- result.try(
    text_or(account, "label", id) |> result.replace_error(invalid),
  )
  Ok(#(id, endpoint, key, label))
}

fn remember_native(store: String, session: String, identity: String) -> Nil {
  accounts.remember(store, session, identity)
}

fn native_raw(account: NativeAccount) -> Dynamic {
  credential_store.to_dynamic(account)
}

fn resolve_native(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
) -> Result(List(NativeAccount), String) {
  resolve_rotation(home, store, profile, keys)
  |> result.map(fn(resolved) { resolved.0 })
}

/// `resolve_native` with the profile's rotation.
fn resolve_rotation(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
) -> Result(#(List(NativeAccount), credential_store.Rotation), String) {
  use #(values, rotation) <- result.try(resolve_values(
    home,
    store,
    profile,
    keys,
  ))
  validate_accounts(values) |> result.map(fn(values) { #(values, rotation) })
}

/// Ordering reads identity, so validate every candidate before it runs.
fn validate_accounts(
  values: List(NativeAccount),
) -> Result(List(NativeAccount), String) {
  use <- bool.guard(
    when: list.all(values, fn(value) { result.is_ok(fields(value)) }),
    return: Ok(values),
  )
  Error("Account credential is invalid")
}

fn environment_native(
  store: String,
  variable: String,
) -> Option(NativeAccount) {
  case albedo_env.lookup(variable) {
    None -> None
    Some(raw) ->
      case string.trim(raw) {
        "" -> None
        value -> {
          let id = "env:" <> variable
          Some(
            dict.from_list([
              #("type", dyn("key")),
              #("apiKey", dyn(value)),
              #("endpoint", dyn("")),
              #("label", dyn("$" <> variable)),
              #("_albedo_account_id", dyn(id)),
              #("source", dyn("env")),
              #("limitedUntil", dyn(accounts.noted(store, id))),
              #("limitedAt", dyn(accounts.noted_at(store, id))),
              #("trimmed_env", dyn(True)),
            ]),
          )
        }
      }
  }
}

const unavailable = "Account is unavailable or changed"

fn mark_selected(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
  account: NativeAccount,
  lasting: Bool,
) -> Result(rotation.Limited, String) {
  settings_store.lock(
    home,
    fn() { mark_selected_locked(home, store, profile, keys, account, lasting) },
    fn(failure) {
      Error(settings_store.reason(failure, busy: "Credential store is busy"))
    },
  )
}

fn mark_selected_locked(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
  account: NativeAccount,
  lasting: Bool,
) -> Result(rotation.Limited, String) {
  let until =
    albedo_clock.system_ms()
    + case lasting {
      True -> 900_000
      False -> 30_000
    }
  let id = native_id(account)
  use key <- result.try(
    credential_store.text(account, "apiKey")
    |> result.replace_error(unavailable),
  )
  let endpoint = endpoint_of(account)
  let marked = case text_or(account, "source", "saved") {
    Ok("saved") -> mark_saved_account(home, store, id, key, endpoint, until)
    Ok("env") -> mark_env_account(store, account, id, key, until)
    Ok("inline") ->
      mark_inline_account(home, store, profile, keys, id, key, endpoint, until)
    Ok("cli") ->
      case id {
        Ok(id) -> {
          accounts.note(store, id, until)
          Ok(Nil)
        }
        Error(_) -> Error(unavailable)
      }
    _ -> Error(unavailable)
  }
  use _ <- result.try(marked)
  summary(home, store, profile, keys, account, lasting, until)
}

fn mark_saved_account(
  home: String,
  store: String,
  id: Result(String, Nil),
  key: String,
  endpoint: Dynamic,
  until: Int,
) -> Result(Nil, String) {
  accounts.mark_exact(
    credential_store.path(home),
    store,
    saved_hit(id, key, endpoint),
    until,
    None,
  )
  |> result.replace(Nil)
}

/// Matches the saved key account with this identity, key and endpoint.
fn saved_hit(
  id: Result(String, Nil),
  key: String,
  endpoint: Dynamic,
) -> fn(Dynamic) -> Bool {
  fn(value) {
    case credential_store.object(value) {
      Ok(value) ->
        credential_store.text(value, "type") == Ok("key")
        && credential_store.text(value, "apiKey") == Ok(key)
        && native_id(value) == id
        && endpoint_of(value) == endpoint
      Error(_) -> False
    }
  }
}

fn mark_env_account(
  store: String,
  account: NativeAccount,
  id: Result(String, Nil),
  key: String,
  until: Int,
) -> Result(Nil, String) {
  case id {
    Ok("env:" <> variable) ->
      case albedo_env.lookup(variable) {
        None -> Error(unavailable)
        Some(raw) -> {
          // Direct fallback trims. Catalog environment accounts retain
          // raw values.
          let current = case credential_store.flag(account, "trimmed_env") {
            True -> string.trim(raw)
            False -> raw
          }
          use <- bool.guard(when: current != key, return: Error(unavailable))
          accounts.note(store, "env:" <> variable, until)
          Ok(Nil)
        }
      }
    _ -> Error(unavailable)
  }
}

fn mark_inline_account(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
  id: Result(String, Nil),
  key: String,
  endpoint: Dynamic,
  until: Int,
) -> Result(Nil, String) {
  case id, resolve_values(home, store, profile, keys) {
    Ok(expected_id), Ok(#([current], _)) -> {
      let matches =
        credential_store.text(current, "source") == Ok("inline")
        && native_id(current) == Ok(expected_id)
        && credential_store.text(current, "apiKey") == Ok(key)
        && endpoint_of(current) == endpoint
      use <- bool.guard(when: !matches, return: Error(unavailable))
      accounts.note(store, expected_id, until)
      Ok(Nil)
    }
    _, _ -> Error(unavailable)
  }
}

/// The saved endpoint, `""` when absent.
fn endpoint_of(value: credential_store.Object) -> Dynamic {
  case dict.get(value, "endpoint") {
    Ok(endpoint) -> endpoint
    Error(_) -> dyn("")
  }
}

fn summary(
  home: String,
  store: String,
  profile: String,
  keys: KeyEnvironment,
  account: NativeAccount,
  lasting: Bool,
  until: Int,
) -> Result(rotation.Limited, String) {
  let id = native_identity(account)
  let now = albedo_clock.system_ms()
  let next = case resolve_values(home, store, profile, keys) {
    Ok(#(values, _)) ->
      list.filter(values, fn(value) {
        native_id(value) != Ok(id)
        && accounts.ready(native_raw(value), None, now)
      })
    Error(_) -> []
  }
  // Siblings are reread after the mark and are not validated, so a hand-edited
  // label that is not a string names the account by its identity instead.
  let name = case next {
    [value, ..] -> label_or_identity(value)
    [] -> ""
  }
  let label = credential_store.text(account, "label") |> result.unwrap(id)
  Ok(rotation.Limited(label, accounts.local_time(until), name, lasting, None))
}

/// Saved keys with a nonempty secret. Reads a snapshot only. Providers keep
/// their own endpoint and candidate policy.
fn stored_native(
  home: String,
  store: String,
) -> Result(List(NativeAccount), String) {
  use <- settings_store.with_lock(home)
  let values = case credential_store.accounts(credential_store.path(home)) {
    Ok(data) ->
      credential_store.values(data, store)
      |> list.filter(fn(value) {
        credential_store.text(value, "type") == Ok("key")
        && case credential_store.text(value, "apiKey") {
          Ok(key) -> key != ""
          Error(_) -> False
        }
      })
    Error(_) -> []
  }
  validate_accounts(values)
}

fn environment_accounts_native(
  home: String,
  store: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> List(NativeAccount) {
  environment_values(home, store, endpoint, keys)
}

fn selected_native(account: NativeAccount) -> Bool {
  credential_store.flag(account, "selected")
}

fn dyn(value: a) -> Dynamic {
  credential_store.to_dynamic(value)
}
