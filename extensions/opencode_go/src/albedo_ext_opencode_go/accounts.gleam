//// OpenCode Go's mixed Console subscription and plain-key policy.

import albedo_clock
import albedo_env
import albedo_http/buffered
import albedo_model as types
import albedo_openai/catalog as model_catalog
import albedo_sdk/credentials
import albedo_sdk/http
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/oauth
import albedo_sdk/rotation
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

pub type Subscription {
  Subscription(
    access: String,
    refresh: Option(String),
    expires: Int,
    server: String,
    account_id: String,
    org_id: String,
    email: String,
    org_name: String,
  )
}

pub type Credential {
  OAuth(Subscription)
  Key(String)
}

pub type Account {
  Account(
    credential: Credential,
    public_id: String,
    endpoint: String,
    label: String,
  )
}

type Profile {
  Profile(endpoint: String, inline: Bool, bound: Bool)
}

const store = "opencode-go"

const default_endpoint = "https://opencode.ai/inference/go/v1"

const default_console = "https://opencode.ai/console"

/// The OpenCode Console server, read from the environment each time so a test
/// can point a running daemon at a local server.
fn console_server() -> String {
  case albedo_env.get("OPENCODE_CONSOLE_SERVER") {
    "" -> default_console
    value -> model_catalog.root(value)
  }
}

const client_id = "opencode-cli"

/// OpenCode Console's device sign-in. It is built when a sign-in starts, so
/// the console override is read then.
pub fn device_flow() -> oauth.DeviceFlow {
  let server = console_server()
  oauth.DeviceFlow(
    server:,
    code_path: "/auth/device/code",
    token_path: "/auth/device/token",
    payload: oauth.Json(
      code: [
        #("client_id", json.string(client_id)),
        #("supports_org_scope", json.bool(True)),
      ],
      token: [
        #("client_id", json.string(client_id)),
        #(
          "grant_type",
          json.string("urn:ietf:params:oauth:grant-type:device_code"),
        ),
      ],
    ),
    headers: [#("accept", "application/json"), #("user-agent", "albedo/1.0")],
    progress: "Waiting for authorization in your browser…",
    instructions: fn(code, _url) {
      "Confirm code " <> code <> " in your browser and select Authorize."
    },
    credential: fn(token) { device_credential(server, token) },
  )
}

/// The stored credential for an approved sign-in: the rotating refresh token
/// is required, and the user and organization lookups name the account.
fn device_credential(
  server: String,
  token: Dict(String, Dynamic),
) -> Result(Dict(String, Dynamic), String) {
  let access = token_field(token, "access_token")
  case token_field(token, "refresh_token") {
    "" -> Error("OpenCode Console token response is incomplete.")
    refresh -> {
      let expires_in = case dict.get(token, "expires_in") {
        Ok(value) -> positive_seconds(value, 3600)
        Error(Nil) -> 3600
      }
      let user = console_user(server, access)
      let orgs = console_orgs(server, access)
      Ok(console_credential(
        server:,
        access:,
        refresh:,
        expires: albedo_clock.system_ms() + expires_in * 1000 - 60_000,
        granted_org: token_field(token, "org_id"),
        user:,
        orgs:,
      ))
    }
  }
}

/// A console user's `id` and `email`, each empty when absent.
type ConsoleUser {
  ConsoleUser(id: String, email: String)
}

/// One console organization: `#(id, name)`.
type ConsoleOrg =
  #(String, String)

/// The credential object for a sign-in, given what the console said.
/// `orgs` are in `sort_orgs` order; the granted organization is preferred
/// and otherwise the first is chosen.
fn console_credential(
  server server: String,
  access access: String,
  refresh refresh: String,
  expires expires: Int,
  granted_org granted_org: String,
  user user: ConsoleUser,
  orgs orgs: List(ConsoleOrg),
) -> Dict(String, Dynamic) {
  let #(org_id, org_name) = select_org(granted_org, orgs)
  let account_id = case user.id, org_id {
    "", "" -> credentials.fingerprint(refresh)
    "", _ -> org_id
    id, _ -> id
  }
  let optional = fn(name, value) {
    case value {
      "" -> []
      _ -> [#(name, dynamic.string(value))]
    }
  }
  [
    [
      #("type", dynamic.string("oauth")),
      #("access", dynamic.string(access)),
      #("refresh", dynamic.string(refresh)),
      #("expires", dynamic.int(expires)),
      #("accountId", dynamic.string(account_id)),
      #("server", dynamic.string(server)),
    ],
    optional("email", user.email),
    optional("orgId", org_id),
    optional("orgName", org_name),
  ]
  |> list.flatten
  |> dict.from_list
}

/// Organizations by lowercased name, then id.
fn sort_orgs(orgs: List(ConsoleOrg)) -> List(ConsoleOrg) {
  list.sort(orgs, fn(left, right) {
    case string.compare(string.lowercase(left.1), string.lowercase(right.1)) {
      order.Eq -> string.compare(left.0, right.0)
      other -> other
    }
  })
}

/// Uses the granted ID, adding its name if listed. Without a granted ID,
/// uses the first organization.
fn select_org(granted: String, orgs: List(ConsoleOrg)) -> ConsoleOrg {
  case granted, orgs {
    "", [first, ..] -> first
    "", [] -> #("", "")
    _, _ ->
      list.find(orgs, fn(org) { org.0 == granted })
      |> result.unwrap(#(granted, ""))
  }
}

fn console_user(server: String, access: String) -> ConsoleUser {
  let nonempty = decode.one_of(decode.string, [decode.success("")])
  console_get(server <> "/api/user", access, {
    use id <- decode.optional_field("id", "", nonempty)
    use email <- decode.optional_field("email", "", nonempty)
    decode.success(ConsoleUser(id:, email:))
  })
  |> result.unwrap(ConsoleUser("", ""))
}

fn console_orgs(server: String, access: String) -> List(ConsoleOrg) {
  let org = {
    use id <- decode.field("id", decode.string)
    use name <- decode.field("name", decode.string)
    case id, name {
      "", _ | _, "" -> decode.success(Error(Nil))
      _, _ -> decode.success(Ok(#(id, name)))
    }
  }
  console_get(
    server <> "/api/orgs",
    access,
    decode.list(decode.one_of(org, [decode.success(Error(Nil))])),
  )
  |> result.map(fn(orgs) { sort_orgs(result.values(orgs)) })
  |> result.unwrap([])
}

fn console_get(
  url: String,
  access: String,
  decoder: decode.Decoder(value),
) -> Result(value, Nil) {
  case
    http.get(
      url,
      [
        #("authorization", "Bearer " <> access),
        #("accept", "application/json"),
        #("user-agent", "albedo/1.0"),
      ],
      buffered.Timeouts(30_000, 10_000),
    )
  {
    Ok(#(200, body)) ->
      json.parse_bits(body, decoder) |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

/// A token response string field, empty when absent or not a string.
fn token_field(token: Dict(String, Dynamic), name: String) -> String {
  dict.get(token, name)
  |> result.try(fn(value) {
    decode.run(value, decode.string) |> result.replace_error(Nil)
  })
  |> result.unwrap("")
}

/// Uses a positive integer or rounds a positive float, which may produce zero.
/// Other inputs use the default.
fn positive_seconds(value: Dynamic, default: Int) -> Int {
  case decode.run(value, decode.int), decode.run(value, decode.float) {
    Ok(seconds), _ if seconds > 0 -> seconds
    _, Ok(seconds) if seconds >. 0.0 -> float.round(seconds)
    _, _ -> default
  }
}

fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.optional_field("type", "", credentials.lenient_text())
  use id <- decode.optional_field(
    "_albedo_account_id",
    "",
    credentials.lenient_text(),
  )
  use endpoint <- decode.optional_field(
    "endpoint",
    "",
    credentials.lenient_text(),
  )
  use label <- decode.optional_field("label", "", credentials.lenient_text())
  case kind {
    "oauth" -> {
      use access <- decode.optional_field(
        "access",
        "",
        credentials.lenient_text(),
      )
      use refresh <- decode.optional_field(
        "refresh",
        None,
        decode.map(credentials.lenient_text(), Some),
      )
      use expires <- decode.optional_field(
        "expires",
        0,
        decode.one_of(decode.int, [decode.success(0)]),
      )
      use server <- decode.optional_field(
        "server",
        "",
        credentials.lenient_text(),
      )
      use account_id <- decode.optional_field(
        "accountId",
        "",
        credentials.lenient_text(),
      )
      use org_id <- decode.optional_field(
        "orgId",
        "",
        credentials.lenient_text(),
      )
      use email <- decode.optional_field(
        "email",
        "",
        credentials.lenient_text(),
      )
      use org_name <- decode.optional_field(
        "orgName",
        "",
        credentials.lenient_text(),
      )
      decode.success(Account(
        OAuth(Subscription(
          access,
          refresh,
          expires,
          server,
          account_id,
          org_id,
          email,
          org_name,
        )),
        id,
        endpoint,
        label,
      ))
    }
    _ -> {
      use key <- decode.field("apiKey", decode.string)
      decode.success(Account(Key(key), id, endpoint, label))
    }
  }
}

fn first(values: List(String)) -> String {
  list.find(values, fn(v) { v != "" }) |> result.unwrap("")
}

fn profile(home: String, name: String) -> Result(Profile, String) {
  credentials.profile(home, name, {
    use endpoint <- decode.optional_field(
      "baseUrl",
      "",
      credentials.lenient_text(),
    )
    use key <- decode.optional_field("apiKey", "", credentials.lenient_text())
    use id <- decode.optional_field(
      "accountId",
      None,
      decode.optional(decode.string),
    )
    use ids <- decode.optional_field(
      "accountIds",
      None,
      decode.optional(decode.list(decode.string)),
    )
    decode.success(Profile(
      model_catalog.root(
        first([
          endpoint,
          albedo_env.get("OPENCODE_GO_BASE_URL"),
          default_endpoint,
        ]),
      ),
      key != "",
      id != None || ids != None,
    ))
  })
}

pub fn access(account: Account) -> String {
  case account.credential {
    Key(key) -> key
    OAuth(value) -> value.access
  }
}

pub fn org_id(account: Account) -> String {
  case account.credential {
    Key(_) -> ""
    OAuth(value) -> value.org_id
  }
}

fn identity(account: Account) -> String {
  case account.credential {
    Key(key) -> token_identity(key)
    OAuth(v) ->
      account_identity(
        v.account_id,
        v.org_id,
        v.email,
        option.unwrap(v.refresh, v.access),
      )
  }
}

fn token_identity(token: String) -> String {
  case token {
    "" -> ""
    token -> credentials.fingerprint(token)
  }
}

fn account_identity(
  account_id: String,
  org_id: String,
  email: String,
  token: String,
) -> String {
  case account_id != "" && org_id != "" && account_id != org_id {
    True -> account_id <> ":" <> org_id
    False -> first([account_id, org_id, email, token_identity(token)])
  }
}

/// Login also lists incomplete legacy rows. Presence, including an empty or
/// malformed token, stops the refresh/access/apiKey/key fallback chain.
pub fn login_identity(credential: Dynamic) -> String {
  let token = first_present(credential, ["refresh", "access", "apiKey", "key"])
  account_identity(
    credentials.text(credential, "accountId"),
    credentials.text(credential, "orgId"),
    credentials.text(credential, "email"),
    token,
  )
}

fn first_present(credential: Dynamic, fields: List(String)) -> String {
  case fields {
    [] -> ""
    [field, ..rest] ->
      case decode.run(credential, decode.at([field], decode.dynamic)) {
        Ok(value) -> decode.run(value, decode.string) |> result.unwrap("")
        Error(_) -> first_present(credential, rest)
      }
  }
}

fn oauth_label(email: String, org_name: String, account_id: String) -> String {
  case email != "" && org_name != "" {
    True -> email <> " · " <> org_name
    False -> first([email, org_name, account_id, "OpenCode Go"])
  }
}

pub fn login_label(credential: Dynamic) -> String {
  oauth_label(
    credentials.text(credential, "email"),
    credentials.text(credential, "orgName"),
    credentials.text(credential, "accountId"),
  )
}

fn order_identity(account: Account) -> String {
  first([
    account.public_id,
    case access(account) {
      "" -> ""
      token -> credentials.fingerprint(token)
    },
  ])
}

fn label(account: Account) -> String {
  let fallback = case account.credential {
    Key(_) -> "OpenCode Go key"
    OAuth(v) -> oauth_label(v.email, v.org_name, v.account_id)
  }
  first([account.label, fallback])
}

fn renew(
  account: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  case credentials.value(account).credential {
    Key(_) -> Ok(account)
    OAuth(previous) ->
      case
        previous.expires > albedo_clock.system_ms() + 60_000
        || option.unwrap(previous.refresh, "") == ""
      {
        True -> Ok(account)
        False ->
          credentials.renew(
            account,
            decoder(),
            identity,
            encode_patch,
            fn(current) { renew_oauth_account(current, previous) },
          )
      }
  }
}

fn renew_oauth_account(
  current: Account,
  previous: Subscription,
) -> Result(Account, String) {
  case current.credential {
    Key(_) -> Error("OpenCode Go credential changed during refresh")
    OAuth(value) -> {
      use <- bool.guard(
        when: value.expires > albedo_clock.system_ms() + 60_000,
        return: Ok(current),
      )
      use <- bool.guard(
        when: value.refresh != previous.refresh,
        return: Error("OpenCode Go credential changed during refresh"),
      )
      refresh(value)
      |> result.map(fn(updated) {
        Account(..current, credential: OAuth(updated))
      })
    }
  }
}

fn seconds() -> decode.Decoder(Int) {
  decode.one_of(decode.int, [
    decode.map(decode.float, fn(v) { float.round(v) }),
    decode.success(3600),
  ])
  |> decode.map(fn(v) {
    case v > 0 {
      True -> v
      False -> 3600
    }
  })
}

fn refresh(previous: Subscription) -> Result(Subscription, String) {
  let server =
    model_catalog.root(
      first([
        previous.server,
        albedo_env.get("OPENCODE_CONSOLE_SERVER"),
        default_console,
      ]),
    )
  use #(status, body) <- result.try(http.retrying(
    fn() {
      http.post_json(
        server <> "/auth/device/token",
        [#("accept", "application/json"), #("user-agent", "albedo/1.0")],
        json.object([
          #("grant_type", json.string("refresh_token")),
          #("refresh_token", json.string(option.unwrap(previous.refresh, ""))),
          #("client_id", json.string("opencode-cli")),
        ]),
        buffered.Timeouts(30_000, 10_000),
      )
    },
    albedo_clock.sleep,
  ))
  case status {
    200 -> {
      use #(access, refresh, expires, org) <- result.try(
        json.parse_bits(body, {
          use access <- decode.field("access_token", decode.string)
          use refresh <- decode.field("refresh_token", decode.string)
          use expires <- decode.optional_field("expires_in", 3600, seconds())
          use org <- decode.optional_field(
            "org_id",
            "",
            credentials.lenient_text(),
          )
          decode.success(#(access, refresh, expires, org))
        })
        |> result.replace_error("OpenCode Go refresh response is invalid"),
      )
      case access != "" && refresh != "" {
        False -> Error("OpenCode Go refresh response is invalid")
        True ->
          Ok(
            Subscription(
              ..previous,
              access: access,
              refresh: Some(refresh),
              expires: albedo_clock.system_ms() + expires * 1000 - 60_000,
              org_id: first([org, previous.org_id]),
            ),
          )
      }
    }
    _ -> Error("OpenCode Go token refresh failed")
  }
}

fn encode_patch(account: Account) -> json.Json {
  case account.credential {
    Key(_) -> json.object([])
    OAuth(v) ->
      json.object([
        #("access", json.string(v.access)),
        #("refresh", json.string(option.unwrap(v.refresh, ""))),
        #("expires", json.int(v.expires)),
        #("orgId", json.string(v.org_id)),
      ])
  }
}

fn candidates(
  home: String,
  name: String,
  keys: KeyEnvironment,
) -> Result(List(credentials.Stored(Account)), String) {
  use profile <- result.try(profile(home, name))
  use values <- result.try(credentials.candidates_at(
    home,
    store,
    name,
    profile.endpoint,
    decoder(),
    keys,
  ))
  case profile.inline, profile.bound {
    True, _ -> Ok(values)
    False, True -> credentials.bound(home, name, values)
    False, False -> {
      let oauth =
        list.filter(values, fn(v) {
          case credentials.value(v).credential {
            OAuth(_) -> True
            _ -> False
          }
        })
      let selected = list.filter(oauth, credentials.selected)
      let chosen = case selected {
        [] -> oauth
        _ -> selected
      }
      case chosen {
        [] ->
          Ok(
            list.filter(values, fn(v) {
              string.starts_with(credentials.public_id(v), "env:")
            })
            |> list.take(1),
          )
        _ -> Ok(list.take(chosen, 1))
      }
    }
  }
}

pub fn endpoint(
  home: String,
  name: String,
  account: Account,
) -> Result(String, String) {
  profile(home, name)
  |> result.map(fn(p) { first([account.endpoint, p.endpoint]) })
}

pub fn select(
  home: String,
  name: String,
  session: String,
  keys: KeyEnvironment,
) -> Result(credentials.Stored(Account), String) {
  use values <- result.try(candidates(home, name, keys))
  use account <- result.try(
    credentials.order(store, values, session, order_identity, None)
    |> list.first
    |> result.replace_error(
      "OpenCode Go is not authenticated; add an account or key in /login",
    ),
  )
  use account <- result.try(renew(account))
  use _ <- result.try(case access(credentials.value(account)) {
    "" -> Error("OpenCode Go account has no access token; run /login")
    _ -> Ok(Nil)
  })
  credentials.remember(
    store,
    session,
    order_identity(credentials.value(account)),
  )
  Ok(account)
}

pub fn limited(
  home: String,
  name: String,
  keys: KeyEnvironment,
  account: credentials.Stored(Account),
  limit: types.RateLimit,
) -> Result(rotation.Limited, String) {
  let lasting = limit.limit == Some(types.Lasting)
  let until =
    albedo_clock.system_ms()
    + case lasting {
      True -> 900_000
      False -> 30_000
    }
  use _ <- result.try(credentials.mark(account, until, None))
  let next =
    candidates(home, name, keys)
    |> result.unwrap([])
    |> list.find(fn(v) {
      access(credentials.value(v)) != access(credentials.value(account))
      && credentials.ready(v, None, albedo_clock.system_ms())
    })
    |> result.map(fn(v) { label(credentials.value(v)) })
    |> result.unwrap("")
  Ok(rotation.Limited("", oauth.local_time(until), next, lasting, None))
}

pub fn quota(home: String) -> List(#(String, json.Json)) {
  credentials.accounts(home, store, decoder())
  |> result.unwrap([])
  |> list.filter_map(fn(v) {
    use stored <- result.try(renew(v) |> result.replace_error(Nil))
    let account = credentials.value(stored)
    case account.credential {
      OAuth(_) ->
        case identity(account) != "" && string.trim(access(account)) != "" {
          True ->
            Ok(#(
              label(Account(..account, label: "")),
              json.object([
                #("kind", json.string("apiKey")),
                #("apiKey", json.string(string.trim(access(account)))),
              ]),
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

pub fn discovery(
  home: String,
  requested: String,
  keys: KeyEnvironment,
) -> Result(#(String, String), String) {
  let profiles =
    credentials.profiles(home).entries
    |> list.filter(fn(p) { p.provider == store })
  let names = case profiles {
    [] -> [""]
    _ -> list.map(profiles, fn(p) { p.name })
  }
  let values =
    names
    |> list.flat_map(fn(name) {
      candidates(home, name, keys)
      |> result.unwrap([])
      |> list.filter_map(fn(v) {
        let account = credentials.value(v)
        endpoint(home, name, account)
        |> result.map(fn(url) { #(url, v) })
      })
    })
  let at =
    list.filter(values, fn(v) {
      model_catalog.root(v.0) == model_catalog.root(requested)
    })
  use #(url, chosen) <- result.try(
    list.first(list.append(at, values))
    |> result.replace_error("no OpenCode Go API key found"),
  )
  use chosen <- result.map(renew(chosen))
  #(url, access(credentials.value(chosen)))
}
