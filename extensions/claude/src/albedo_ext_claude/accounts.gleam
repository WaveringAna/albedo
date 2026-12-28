//// Claude subscription credentials. Persistence and account bindings belong to
//// credentials; the token protocol and freshness policy belong here.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_http/buffered
import albedo_process/lock
import albedo_process/memo
import albedo_sdk/credentials
import albedo_sdk/http
import albedo_sdk/usage_feed
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Account {
  Account(
    access: String,
    refresh: String,
    expires: Option(Int),
    account_id: Option(String),
    email: Option(String),
    /// The account UUID recorded from the account profile; `None` on an
    /// older sign-in that `record_subscription` has not reached yet.
    account_uuid: Option(String),
    organization_uuid: Option(String),
    organization_name: Option(String),
    plan: Option(String),
  )
}

pub fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.field("type", decode.string)
  use access <- decode.optional_field("access", "", credentials.lenient_text())
  use refresh <- decode.optional_field(
    "refresh",
    "",
    credentials.lenient_text(),
  )
  use expires <- decode.optional_field(
    "expires",
    Some(0),
    decode.one_of(decode.map(decode.int, Some), [decode.success(None)]),
  )
  use id <- decode.optional_field(
    "accountId",
    None,
    decode.map(decode.string, Some),
  )
  use email <- decode.optional_field(
    "email",
    None,
    decode.map(decode.string, Some),
  )
  use account_uuid <- decode.optional_field(
    "accountUuid",
    None,
    decode.one_of(decode.map(decode.string, Some), [decode.success(None)]),
  )
  use organization_uuid <- decode.optional_field(
    "organizationUuid",
    None,
    decode.optional(decode.string),
  )
  use organization_name <- decode.optional_field(
    "organizationName",
    None,
    decode.optional(decode.string),
  )
  use plan <- decode.optional_field(
    "plan",
    None,
    decode.optional(decode.string),
  )
  case kind {
    "oauth" ->
      decode.success(Account(
        access,
        refresh,
        expires,
        id,
        email,
        account_uuid,
        organization_uuid,
        organization_name,
        plan,
      ))
    _ ->
      decode.failure(
        Account("", "", None, None, None, None, None, None, None),
        "Claude OAuth credential",
      )
  }
}

pub fn identity(account: Account) -> String {
  account_identity(account.account_id, account.email, account.refresh)
}

fn account_identity(
  id: Option(String),
  email: Option(String),
  refresh: String,
) -> String {
  case id, email {
    None, None -> credentials.fingerprint(refresh)
    None, Some(email) -> email
    Some(id), _ -> id
  }
}

/// The account a stored sign-in names when signing in again matches it. A
/// recorded subscription (`accountUuid` and `organizationUuid`) names it,
/// so an older sign-in whose `accountId` is a token fingerprint is still
/// replaced in place by a new sign-in to the same account. Otherwise
/// presence stops fallback, including empty or malformed legacy identity
/// fields.
pub fn login_identity(credential: Dynamic) -> String {
  let recorded =
    subscription_identity(Subscriber(
      account: nonempty(credentials.text(credential, "accountUuid")),
      organization: nonempty(credentials.text(credential, "organizationUuid")),
      organization_name: None,
      email: None,
      plan: None,
    ))
  case recorded {
    Some(identity) -> identity
    None ->
      account_identity(
        present_text(credential, "accountId"),
        present_text(credential, "email"),
        credentials.text(credential, "refresh"),
      )
  }
}

/// Record the subscription an older sign-in belongs to, read from the
/// account profile its access token reaches, so a later sign-in to the same
/// account replaces it. Its `accountId`, which selection names it by, is kept.
fn record_subscription(
  stored: credentials.Stored(Account),
  found: Subscriber,
) -> Nil {
  let raw = credentials.value(stored)
  let fields =
    [
      #("accountUuid", found.account, raw.account_uuid),
      #("organizationUuid", found.organization, raw.organization_uuid),
      #("organizationName", found.organization_name, raw.organization_name),
      #("plan", found.plan, raw.plan),
    ]
    |> list.filter_map(fn(field) {
      case field.1 {
        Some(text) if field.1 != field.2 -> Ok(#(field.0, json.string(text)))
        _ -> Error(Nil)
      }
    })
  use <- bool.guard(fields == [], Nil)
  let _recorded =
    credentials.renew(
      stored,
      decoder(),
      identity,
      fn(_) { json.object(fields) },
      fn(current) {
        case current.access == raw.access {
          True -> Ok(current)
          False -> Error("Claude access token changed")
        }
      },
    )
  Nil
}

fn present_text(credential: Dynamic, field: String) -> Option(String) {
  case decode.run(credential, decode.at([field], decode.dynamic)) {
    Error(_) -> None
    Ok(value) -> Some(decode.run(value, decode.string) |> result.unwrap(""))
  }
}

pub fn select(
  home: String,
  session: String,
  profile: String,
) -> Result(credentials.Stored(Account), String) {
  use values <- result.try(
    credentials.accounts(home, "anthropic", decoder())
    |> result.replace_error(signed_out),
  )
  use values <- result.try(credentials.bound(home, profile, values))
  first(credentials.order("claude", values, session, identity, None), session)
}

const signed_out =
  "Claude is not authenticated; run /login and add a Claude account"

fn first(
  values: List(credentials.Stored(Account)),
  session: String,
) -> Result(credentials.Stored(Account), String) {
  case values {
    [] -> Error(signed_out)
    [stored, ..rest] ->
      case try_ready(stored, session) {
        Ok(ready) -> Ok(ready)
        Error(_) -> first(rest, session)
      }
  }
}

fn try_ready(
  stored: credentials.Stored(Account),
  session: String,
) -> Result(credentials.Stored(Account), String) {
  let value = credentials.value(stored)
  use <- bool.guard(
    when: value.access == "" || value.refresh == "",
    return: Error(signed_out),
  )
  use ready <- result.map(renew(stored))
  credentials.remember("claude", session, identity(credentials.value(ready)))
  ready
}

fn renew(
  stored: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  case refresh_stored(stored) {
    Error(reason) if reason == refused -> {
      let _refused = credentials.refuse(stored)
      Error(reason)
    }
    other -> other
  }
}

fn refresh_stored(
  stored: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  let initial = credentials.value(stored)
  use _ <- result.try(valid_expiry(initial))
  use <- bool.guard(when: is_fresh(initial), return: Ok(stored))
  credentials.renew(stored, decoder(), identity, encode, fn(current) {
    refresh_current(current, initial.refresh)
  })
}

fn is_fresh(account: Account) -> Bool {
  option.unwrap(account.expires, 0) > albedo_clock.system_ms() + 60_000
}

fn refresh_current(
  current: Account,
  expected_refresh: String,
) -> Result(Account, String) {
  use _ <- result.try(valid_expiry(current))
  use <- bool.guard(when: is_fresh(current), return: Ok(current))
  use <- bool.guard(
    when: current.refresh == "",
    return: Error("stored Claude credential has no refresh token"),
  )
  use <- bool.guard(
    when: current.refresh != expected_refresh,
    return: Error("Claude credential changed during refresh"),
  )
  use updated <- result.map(post(
    [
      #("grant_type", json.string("refresh_token")),
      #("client_id", json.string(client_id)),
      #("refresh_token", json.string(current.refresh)),
    ],
    "refresh",
  ))
  Account(
    ..updated,
    account_id: Some(identity(current)),
    email: current.email,
    account_uuid: current.account_uuid,
  )
}

fn valid_expiry(account: Account) -> Result(Nil, String) {
  case account.expires {
    Some(_) -> Ok(Nil)
    None -> Error("stored Claude credential is invalid")
  }
}

/// When a 429 from Claude's subscription API ends, in Unix milliseconds,
/// read from its response headers at `now_ms`. The header names follow
/// Anthropic's rate-limit documentation; no captured response was available
/// to check them against. A `rejected` unified status names the windows
/// that refused the request (`anthropic-ratelimit-unified-5h-status` and
/// `-7d-status`); the latest of their resets (`-5h-reset`, `-7d-reset`,
/// epoch seconds) is when the account has room again. Without per-window
/// statuses the overall `anthropic-ratelimit-unified-reset` is used. Then
/// `retry-after` (seconds), and else a minute.
pub fn limit_until(headers: List(#(String, String)), now_ms: Int) -> Int {
  let rejected = fn(name) { limit_header(headers, name) == Ok("rejected") }
  let unified = case rejected("anthropic-ratelimit-unified-status") {
    False -> []
    True -> {
      let windows =
        [
          #("5h", rejected("anthropic-ratelimit-unified-5h-status")),
          #("7d", rejected("anthropic-ratelimit-unified-7d-status")),
        ]
        |> list.filter_map(fn(window) {
          case window.1 {
            True ->
              future_reset(
                headers,
                now_ms,
                "anthropic-ratelimit-unified-" <> window.0 <> "-reset",
              )
            False -> Error(Nil)
          }
        })
      case windows {
        [] ->
          result.values([
            future_reset(headers, now_ms, "anthropic-ratelimit-unified-reset"),
          ])
        _ -> windows
      }
    }
  }
  case list.reduce(unified, int.max) {
    Ok(until) -> until
    Error(Nil) ->
      case limit_header(headers, "retry-after") |> result.try(int.parse) {
        Ok(seconds) if seconds > 0 -> now_ms + seconds * 1000
        _ -> now_ms + default_limit_ms
      }
  }
}

fn limit_header(
  headers: List(#(String, String)),
  name: String,
) -> Result(String, Nil) {
  list.find_map(headers, fn(header) {
    case string.lowercase(header.0) == name {
      True -> Ok(string.trim(header.1))
      False -> Error(Nil)
    }
  })
}

fn future_reset(
  headers: List(#(String, String)),
  now_ms: Int,
  name: String,
) -> Result(Int, Nil) {
  limit_header(headers, name)
  |> result.try(int.parse)
  |> result.map(fn(seconds) { seconds * 1000 })
  |> result.try(fn(at) {
    case at > now_ms {
      True -> Ok(at)
      False -> Error(Nil)
    }
  })
}

/// How long a 429 without a usable reset keeps a Claude account aside.
const default_limit_ms = 60_000

/// Record a limit on the saved account `stored` until `until`.
pub fn limit(stored: credentials.Stored(Account), until: Int) -> Nil {
  let _marked = credentials.mark(stored, until, None)
  Nil
}

/// Whether the profile has another ready account than `stored` for a
/// request to move to.
pub fn room(
  home: String,
  profile: String,
  stored: credentials.Stored(Account),
) -> Bool {
  let used = identity(credentials.value(stored))
  let now = albedo_clock.system_ms()
  credentials.accounts(home, "anthropic", decoder())
  |> result.try(credentials.bound(home, profile, _))
  |> result.map(fn(bound) {
    credentials.order("claude", bound, "", identity, None)
    |> list.any(fn(value) {
      let account = credentials.value(value)
      identity(account) != used
      && credentials.ready(value, None, now)
      && account.access != ""
      && account.refresh != ""
    })
  })
  |> result.unwrap(False)
}

pub const client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

pub fn exchange(
  code: String,
  state: String,
  verifier: String,
  redirect: String,
) -> Result(Account, String) {
  post(
    [
      #("grant_type", json.string("authorization_code")),
      #("client_id", json.string(client_id)),
      #("code", json.string(code)),
      #("state", json.string(state)),
      #("redirect_uri", json.string(redirect)),
      #("code_verifier", json.string(verifier)),
    ],
    "exchange",
  )
}

fn post(
  fields: List(#(String, json.Json)),
  kind: String,
) -> Result(Account, String) {
  let ask = fn() {
    http.post_json(
      "https://platform.claude.com/v1/oauth/token",
      [#("accept", "application/json")],
      json.object(fields),
      buffered.Timeouts(30_000, 10_000),
    )
  }
  let answer = case kind {
    "refresh" -> http.retrying(ask, albedo_clock.sleep)
    _ -> ask()
  }
  case answer {
    Ok(#(200, body)) -> token(body)
    Ok(#(status, body)) if kind == "refresh" ->
      case credentials.refused(status, body) {
        True -> Error(refused)
        False -> Error(failure(kind, status, body))
      }
    Ok(#(status, body)) -> Error(failure(kind, status, body))
    Error(_) -> Error("Anthropic token request failed")
  }
}

/// What a refresh the token endpoint definitively refused returns; `renew`
/// marks the account as needing sign-in on it.
const refused = "Claude sign-in was refused; run /login to sign in again"

fn failure(kind: String, status: Int, body: BitArray) -> String {
  "Anthropic "
  <> kind
  <> " failed ("
  <> int.to_string(status)
  <> "): "
  <> {
    bit_array.to_string(body)
    |> result.unwrap("")
    |> scalars.take(2048)
  }
}

/// The provider accepts numeric expires_in and subtracts its five-minute margin.
pub fn token(body: BitArray) -> Result(Account, String) {
  let decoder = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.field("refresh_token", decode.string)
    use seconds <- decode.field(
      "expires_in",
      decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
    )
    decode.success(#(access, refresh, seconds))
  }
  use payload <- result.try(
    json.parse_bits(body, decode.dynamic)
    |> result.replace_error("Anthropic token response is invalid"),
  )
  case decode.run(payload, decoder) {
    Ok(#(access, refresh, seconds))
      if access != "" && refresh != "" && seconds >. 0.0
    ->
      Ok(Account(
        access,
        refresh,
        Some(
          albedo_clock.system_ms() + float.round(seconds *. 1000.0) - 300_000,
        ),
        Some(credentials.fingerprint(refresh)),
        None,
        None,
        None,
        None,
        None,
      ))
    _ -> Error("Anthropic token response is incomplete")
  }
}

pub fn encode(account: Account) -> json.Json {
  json.object([
    #("type", json.string("oauth")),
    #("access", json.string(account.access)),
    #("refresh", json.string(account.refresh)),
    #("expires", json.int(option.unwrap(account.expires, 0))),
    #("accountId", json.string(identity(account))),
  ])
}

/// The quota poller's report heals the account's limit mark: a window at 100
/// percent keeps the account aside until the latest such window resets, so
/// rotation passes over it before a request hits the limit. A report with
/// room never clears a mark; marks end on their own or when a request on the
/// account succeeds.
pub fn heal(
  home: String,
  account: String,
  limits: List(usage_feed.Limit),
) -> Nil {
  let now = albedo_clock.system_ms()
  let spent =
    list.filter_map(limits, fn(limit) {
      case limit.used_percent, limit.resets_at {
        Some(used), Some(reset) if used >=. 100.0 && reset > now -> Ok(reset)
        _, _ -> Error(Nil)
      }
    })
  case list.reduce(spent, int.max) {
    Error(Nil) -> Nil
    Ok(until) ->
      credentials.accounts(home, "anthropic", decoder())
      |> result.unwrap([])
      |> list.filter(fn(stored) {
        identity(credentials.value(stored)) == account
        && credentials.until(stored, None) < until
      })
      |> list.each(limit(_, until))
  }
}

pub fn quota(home: String) -> List(#(String, json.Json)) {
  credentials.accounts(home, "anthropic", decoder())
  |> result.unwrap([])
  |> list.filter(fn(stored) { credentials.value(stored).access != "" })
  |> list.map(fn(stored) {
    let current = case credentials.value(stored).refresh {
      "" -> stored
      _ -> renew(stored) |> result.unwrap(stored)
    }
    let value = credentials.value(current)
    #(
      identity(value),
      usage_feed.oauth_credential(
        value.access,
        [
          #("accountId", option.unwrap(value.account_id, "")),
          #("email", option.unwrap(value.email, "")),
        ],
        [],
      ),
    )
  })
  |> list.filter(fn(entry) { entry.0 != "" })
}

/// Resolve the subscription's server identity; native code only hashes the
/// session identifier after this HTTP response has been validated.
pub fn profile(
  stored: credentials.Stored(Account),
  session: String,
) -> Result(#(String, String, String), String) {
  let account = credentials.value(stored)
  let found = subscriber(account.access)
  // the profile is only cached for a minute, one failed read shouldn't end a turn
  case option.or(found.account, account.account_uuid) {
    Some(uuid) ->
      case string.code_unit_size(uuid) == 36 {
        True -> {
          record_subscription(stored, found)
          Ok(#(uuid, device(uuid), ids.seeded_uuid(session)))
        }
        False -> Error("Claude profile has no account UUID")
      }
    _ -> Error("could not read Claude account UUID")
  }
}

/// What the account profile says about a subscription. Each field is
/// `None` when the profile does not report it.
pub type Subscriber {
  Subscriber(
    account: Option(String),
    organization: Option(String),
    organization_name: Option(String),
    email: Option(String),
    plan: Option(String),
  )
}

/// The account a subscription signs in to: the account UUID with its
/// organization's UUID, since one login can belong to several organizations,
/// each its own subscription. `None` without an account UUID. Never the
/// email: several accounts can share one.
pub fn subscription_identity(subscriber: Subscriber) -> Option(String) {
  case subscriber.account, subscriber.organization {
    Some(account), Some(organization) -> Some(account <> ":" <> organization)
    Some(account), None -> Some(account)
    None, _ -> None
  }
}

/// The subscription behind an access token, from the account profile. A
/// profile that cannot be read reports nothing; signing in does not depend
/// on it.
pub fn subscriber(access: String) -> Subscriber {
  subscriber_with(access, fn() {
    case
      http.get(
        "https://api.anthropic.com/api/oauth/profile",
        [
          #("authorization", "Bearer " <> access),
          #("accept", "application/json"),
        ],
        buffered.Timeouts(15_000, 10_000),
      )
    {
      Ok(#(200, body)) -> Ok(body)
      _ -> Error(Nil)
    }
  })
}

/// Resolve the profile with a transport supplied by the caller.
pub fn subscriber_with(
  access: String,
  fetch: fn() -> Result(BitArray, Nil),
) -> Subscriber {
  let cache = memo.new("claude/oauth-profile", decode.bit_array)
  let key = credentials.fingerprint(access)
  let resolved = case memo.get(cache, key) {
    Ok(body) -> parse_subscriber(body)
    Error(Nil) ->
      lock.hold(#("claude/oauth-profile", key), lock.Within(20_000), fn() {
        case memo.get(cache, key) {
          Ok(body) -> parse_subscriber(body)
          Error(Nil) -> {
            use body <- result.try(fetch())
            use value <- result.map(parse_subscriber(body))
            memo.put_for(cache, key, body, 60_000)
            value
          }
        }
      })
      |> result.flatten
  }
  result.unwrap(resolved, Subscriber(None, None, None, None, None))
}

/// The account profile's `account` and `organization` objects as a
/// `Subscriber`.
pub fn parse_subscriber(body: BitArray) -> Result(Subscriber, Nil) {
  json.parse_bits(body, subscriber_decoder()) |> result.replace_error(Nil)
}

fn subscriber_decoder() -> decode.Decoder(Subscriber) {
  let text = fn(name) {
    decode.optional_field(
      name,
      None,
      decode.one_of(decode.map(decode.string, nonempty), [
        decode.success(None),
      ]),
      decode.success,
    )
  }
  let flag = fn(name) {
    decode.optional_field(
      name,
      False,
      decode.one_of(decode.bool, [decode.success(False)]),
      decode.success,
    )
  }
  let account = {
    use uuid <- decode.then(text("uuid"))
    use email <- decode.then(text("email"))
    use max <- decode.then(flag("has_claude_max"))
    use pro <- decode.then(flag("has_claude_pro"))
    decode.success(
      #(uuid, email, case max, pro {
        True, _ -> Some("Max")
        False, True -> Some("Pro")
        False, False -> None
      }),
    )
  }
  let organization = {
    use uuid <- decode.then(text("uuid"))
    use name <- decode.then(text("name"))
    decode.success(#(uuid, name))
  }
  {
    use account <- decode.field("account", account)
    use organization <- decode.optional_field(
      "organization",
      #(None, None),
      decode.one_of(organization, [decode.success(#(None, None))]),
    )
    decode.success(Subscriber(
      account.0,
      organization.0,
      organization.1,
      account.1,
      account.2,
    ))
  }
}

fn nonempty(text: String) -> Option(String) {
  case string.trim(text) {
    "" -> None
    text -> Some(text)
  }
}

fn device(uuid: String) -> String {
  "albedo:claude-device:" <> digest.hex(digest.sha256(<<uuid:utf8>>))
}
