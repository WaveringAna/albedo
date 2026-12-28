//// ChatGPT subscription policy. The shared credential SDK owns guarded storage.

import albedo_bytes/scalars
import albedo_clock
import albedo_http/buffered
import albedo_model as types
import albedo_sdk/credentials
import albedo_sdk/http
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/usage_feed
import gleam/bit_array
import gleam/bool
import gleam/dict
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
    account_id: String,
    user_id: String,
    email: String,
  )
}

/// Permissive fields for legacy stored accounts shown by /login.
pub fn fields() -> decode.Decoder(Account) {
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
  use id <- decode.optional_field("accountId", "", credentials.lenient_text())
  use user <- decode.optional_field(
    "accountUserId",
    "",
    credentials.lenient_text(),
  )
  use email <- decode.optional_field("email", "", credentials.lenient_text())
  decode.success(Account(access, refresh, expires, id, user, email))
}

pub fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "oauth" -> fields()
    _ ->
      decode.failure(
        Account("", "", None, "", "", ""),
        "Codex OAuth credential",
      )
  }
}

fn first(values: List(String)) -> String {
  list.find(values, fn(value) { value != "" }) |> result.unwrap("")
}

/// The account a credential signs in to: the user and the workspace
/// (`chatgpt_account_id`) together, since one person can sign in to several
/// workspaces on one email and one workspace holds several people. Never the
/// email. A record without either falls back to its token's fingerprint.
pub fn identity(value: Account) -> String {
  let #(workspace, member, _, _) = claims(value.access)
  let workspace = first([workspace, value.account_id])
  let user = first([person(value.access), member, value.user_id])
  case workspace, user {
    "", "" ->
      case value.refresh {
        "" -> ""
        refresh -> credentials.fingerprint(refresh)
      }
    workspace, "" -> workspace
    "", user -> user
    workspace, user -> user <> "@" <> workspace
  }
}

/// The token's user: the auth claim's `chatgpt_user_id`, else its `sub`.
/// Empty for a token that is not a readable JWT.
fn person(token: String) -> String {
  let decoder = {
    use auth <- decode.optional_field(
      "https://api.openai.com/auth",
      "",
      decode.optional_field(
        "chatgpt_user_id",
        "",
        decode.one_of(decode.string, [decode.success("")]),
        decode.success,
      ),
    )
    use subject <- decode.optional_field(
      "sub",
      "",
      decode.one_of(decode.string, [decode.success("")]),
    )
    decode.success(first([auth, subject]))
  }
  case string.split(token, ".") {
    [_, payload, _] ->
      case string.contains(payload, "+") || string.contains(payload, "/") {
        True -> ""
        False ->
          bit_array.base64_url_decode(payload)
          |> result.try(fn(bytes) {
            json.parse_bits(bytes, decoder) |> result.replace_error(Nil)
          })
          |> result.unwrap("")
      }
    _ -> ""
  }
}

pub fn account_id(value: Account) -> String {
  let #(id, _, _, _) = claims(value.access)
  first([id, value.account_id])
}

pub fn email(value: Account) -> String {
  let #(_, _, email, _) = claims(value.access)
  first([email, string.lowercase(value.email)])
}

pub fn plan(value: Account) -> String {
  let #(_, _, _, plan) = claims(value.access)
  plan
}

/// Reads account ID, account user ID, email, and plan from the
/// `https://api.openai.com/auth` and `https://api.openai.com/profile` claims.
/// Email is lowercased. Missing or non-string fields become empty strings.
/// Invalid tokens or non-object claim containers return four empty strings.
/// Padded and unpadded URL-safe base64 are accepted. The signature is not checked.
pub fn claims(token: String) -> #(String, String, String, String) {
  let empty = #("", "", "", "")
  case string.split(token, ".") {
    [_, payload, _] -> payload_claims(payload) |> result.unwrap(empty)
    _ -> empty
  }
}

fn payload_claims(
  payload: String,
) -> Result(#(String, String, String, String), Nil) {
  // The URL-safe alphabet only: the standard one's + and / are malformed.
  use <- bool.guard(
    string.contains(payload, "+") || string.contains(payload, "/"),
    Error(Nil),
  )
  let payload =
    payload
    |> string.replace(" ", "")
    |> string.replace("\t", "")
    |> string.replace("\n", "")
    |> string.replace("\r", "")
  use bytes <- result.try(bit_array.base64_url_decode(payload))
  let members = decode.dict(decode.string, decode.dynamic)
  let decoder = {
    use auth <- decode.optional_field(
      "https://api.openai.com/auth",
      dict.new(),
      members,
    )
    use profile <- decode.optional_field(
      "https://api.openai.com/profile",
      dict.new(),
      members,
    )
    decode.success(#(auth, profile))
  }
  use #(auth, profile) <- result.map(
    json.parse_bits(bytes, decoder) |> result.replace_error(Nil),
  )
  let text = fn(members, key) {
    dict.get(members, key)
    |> result.try(fn(value) {
      decode.run(value, decode.string) |> result.replace_error(Nil)
    })
    |> result.unwrap("")
  }
  #(
    text(auth, "chatgpt_account_id"),
    text(auth, "chatgpt_account_user_id"),
    string.lowercase(text(profile, "email")),
    text(auth, "chatgpt_plan_type"),
  )
}

fn valid(value: Account) -> Bool {
  value.access != ""
  && value.refresh != ""
  && option.is_some(value.expires)
  && account_id(value) != ""
}

pub fn select(
  home: String,
  session: String,
  profile: String,
) -> Result(credentials.Stored(Account), String) {
  use values <- result.try(
    credentials.accounts(home, "openai-codex", decoder())
    |> result.replace_error(signed_out),
  )
  use values <- result.try(credentials.bound(home, profile, values))
  choose(credentials.order("codex", values, session, identity, None), session)
}

const signed_out =
  "Codex is not authenticated; run /login and add a ChatGPT account"

fn choose(
  values: List(credentials.Stored(Account)),
  session: String,
) -> Result(credentials.Stored(Account), String) {
  case values {
    [] -> Error(signed_out)
    [value, ..rest] ->
      case valid(credentials.value(value)) {
        False -> choose(rest, session)
        True ->
          case renew(value) {
            Error(_) -> choose(rest, session)
            Ok(ready) -> {
              credentials.remember(
                "codex",
                session,
                identity(credentials.value(ready)),
              )
              Ok(ready)
            }
          }
      }
  }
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

/// What a refresh the token endpoint definitively refused returns; `renew`
/// marks the account as needing sign-in on it.
const refused = "ChatGPT sign-in was refused; run /login to sign in again"

fn refresh_stored(
  stored: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  let initial = credentials.value(stored)
  use <- bool.guard(when: is_fresh(initial), return: Ok(stored))
  let renewed =
    credentials.renew(stored, decoder(), identity, encode, fn(current) {
      refresh_current(current, initial.refresh)
    })
  case renewed {
    Error("credential store is busy") -> reread_if_fresh(stored, renewed)
    _ -> renewed
  }
}

fn is_fresh(account: Account) -> Bool {
  option.unwrap(account.expires, 0) > albedo_clock.system_ms() + 60_000
}

fn refresh_current(
  current: Account,
  expected_refresh: String,
) -> Result(Account, String) {
  use <- bool.guard(
    when: !valid(current),
    return: Error("stored Codex credential is invalid"),
  )
  use <- bool.guard(when: is_fresh(current), return: Ok(current))
  use <- bool.guard(
    when: current.refresh != expected_refresh,
    return: Error("Codex credential changed during refresh"),
  )
  refresh(current)
}

fn reread_if_fresh(
  stored: credentials.Stored(Account),
  fallback: Result(credentials.Stored(Account), String),
) -> Result(credentials.Stored(Account), String) {
  use current <- result.try(credentials.reread(stored, decoder(), identity))
  let value = credentials.value(current)
  use <- bool.guard(when: valid(value) && is_fresh(value), return: Ok(current))
  fallback
}

pub const client_id = "app_EMoamEEZ73f0CkXaXp7hrann"

fn post(fields: List(#(String, String))) -> Result(#(Int, BitArray), String) {
  http.post_form(
    "https://auth.openai.com/oauth/token",
    [#("accept", "application/json")],
    fields,
    buffered.Timeouts(15_000, 10_000),
  )
}

fn refresh(previous: Account) -> Result(Account, String) {
  case
    http.retrying(
      fn() {
        post([
          #("grant_type", "refresh_token"),
          #("refresh_token", previous.refresh),
          #("client_id", client_id),
        ])
      },
      albedo_clock.sleep,
    )
  {
    Ok(#(200, body)) -> parse_refresh(body, previous)
    Ok(#(status, body)) ->
      case credentials.refused(status, body) {
        True -> Error(refused)
        False ->
          Error("Codex token refresh failed (" <> int.to_string(status) <> ")")
      }
    Error(_) -> Error("Codex token refresh failed")
  }
}

pub fn parse_refresh(
  body: BitArray,
  previous: Account,
) -> Result(Account, String) {
  let decoder = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.optional_field(
      "refresh_token",
      "",
      credentials.lenient_text(),
    )
    use seconds <- decode.field("expires_in", decode.int)
    decode.success(#(access, refresh, seconds))
  }
  use payload <- result.try(
    json.parse_bits(body, decode.dynamic)
    |> result.replace_error("Codex token refresh response is invalid"),
  )
  case decode.run(payload, decoder) {
    Ok(#(access, refresh, seconds)) if access != "" && seconds > 0 -> {
      let #(id, user, email, _) = claims(access)
      let value =
        Account(
          access,
          first([refresh, previous.refresh]),
          Some(albedo_clock.system_ms() + seconds * 1000),
          first([id, previous.account_id]),
          first([user, previous.user_id]),
          first([email, previous.email]),
        )
      case value.refresh != "" && account_id(value) != "" {
        True -> Ok(value)
        False -> Error("refreshed Codex token has no account identity")
      }
    }
    _ -> Error("Codex token refresh response is incomplete")
  }
}

pub fn exchange(
  code: String,
  verifier: String,
  redirect: String,
) -> Result(Account, String) {
  case
    post([
      #("grant_type", "authorization_code"),
      #("client_id", client_id),
      #("code", code),
      #("code_verifier", verifier),
      #("redirect_uri", redirect),
    ])
  {
    Ok(#(200, body)) -> parse_exchange(body)
    Ok(#(status, body)) -> {
      let detail =
        bit_array.to_string(body)
        |> result.unwrap("")
        |> scalars.take(4096)
        |> string.trim
      Error(
        "codex token exchange failed ("
        <> int.to_string(status)
        <> ")"
        <> case detail {
          "" -> ""
          _ -> ": " <> detail
        },
      )
    }
    Error(_) -> Error("codex token exchange failed")
  }
}

fn parse_exchange(body: BitArray) -> Result(Account, String) {
  // Code exchange accepts numeric expiry, unlike refresh's integer expiry.
  let decoder = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.field("refresh_token", decode.string)
    use seconds <- decode.field(
      "expires_in",
      decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
    )
    use token <- decode.optional_field(
      "id_token",
      "",
      credentials.lenient_text(),
    )
    decode.success(#(access, refresh, seconds, token))
  }
  case json.parse_bits(body, decoder) {
    Ok(#(access, refresh, seconds, token))
      if access != "" && refresh != "" && seconds >. 0.0
    -> {
      let #(id, user, email, _) = claims(access)
      let #(fallback_id, fallback_user, fallback_email, _) = claims(token)
      let value =
        Account(
          access,
          refresh,
          Some(albedo_clock.system_ms() + float.round(seconds *. 1000.0)),
          first([id, fallback_id]),
          first([user, fallback_user]),
          first([email, fallback_email]),
        )
      use <- bool.guard(
        when: value.account_id == "",
        return: Error("codex token has no ChatGPT account id"),
      )
      Ok(value)
    }
    _ -> Error("codex token exchange response is incomplete")
  }
}

fn encode(value: Account) -> json.Json {
  json.object([
    #("type", json.string("oauth")),
    #("access", json.string(value.access)),
    #("refresh", json.string(value.refresh)),
    #("expires", json.int(option.unwrap(value.expires, 0))),
    #("accountId", json.string(value.account_id)),
    ..list.filter_map(
      [#("accountUserId", value.user_id), #("email", value.email)],
      fn(field) {
        case field.1 {
          "" -> Error(Nil)
          text -> Ok(#(field.0, json.string(text)))
        }
      },
    )
  ])
}

/// The backend ids of the saved ChatGPT accounts, which the model catalog
/// keeps each account's list under.
pub fn signed_in(home: String) -> List(String) {
  credentials.accounts(home, "openai-codex", decoder())
  |> result.unwrap([])
  |> list.map(fn(stored) { account_id(credentials.value(stored)) })
}

pub fn quota(home: String) -> List(#(String, json.Json)) {
  let entries =
    credentials.accounts(home, "openai-codex", decoder())
    |> result.unwrap([])
    |> list.filter(fn(stored) { credentials.value(stored).access != "" })
    |> list.map(fn(stored) {
      let ready = case valid(credentials.value(stored)) {
        True -> renew(stored) |> result.unwrap(stored)
        False -> stored
      }
      let value = credentials.value(ready)
      #(
        first([
          email(value),
          account_id(value),
          case value.refresh {
            "" -> ""
            refresh -> credentials.fingerprint(refresh)
          },
        ]),
        value,
      )
    })
  // Several accounts can share an email: those are labelled by their
  // workspace too, so their readings stay apart.
  list.map(entries, fn(entry) {
    let #(label, value) = entry
    let shared = list.count(entries, fn(other) { other.0 == label }) > 1
    #(
      case shared {
        True -> label <> " · " <> account_id(value)
        False -> label
      },
      usage_feed.oauth_credential(
        value.access,
        [#("accountId", value.account_id), #("email", value.email)],
        [],
      ),
    )
  })
  |> list.filter(fn(entry) { entry.0 != "" })
}

/// Records `limit` against `stored`. A limit the wire could not attribute to
/// the account, with no reset time, records nothing.
pub fn limited(
  home: String,
  profile: String,
  stored: credentials.Stored(Account),
  limit: types.RateLimit,
) -> Result(rotation.Limited, String) {
  use #(until, lasting) <- result.try(case limit {
    types.RateLimit(Some(kind), Some(until), _) ->
      Ok(#(until, kind == types.Lasting))
    _ -> Error("not_usage_limit")
  })
  use _ <- result.try(credentials.mark(stored, until, None))
  use values <- result.try(credentials.accounts(home, "openai-codex", decoder()))
  use bound <- result.try(credentials.bound(home, profile, values))
  let next =
    credentials.order("codex", bound, "", identity, None)
    |> list.find(fn(value) {
      identity(credentials.value(value)) != identity(credentials.value(stored))
      && credentials.ready(value, None, albedo_clock.system_ms())
    })
    |> result.map(fn(value) { describe(credentials.value(value)) })
    |> result.unwrap("")
  Ok(rotation.Limited(
    describe(credentials.value(stored)),
    oauth.local_time(until),
    next,
    lasting,
    None,
  ))
}

fn describe(value: Account) -> String {
  let name = first([email(value), account_id(value), "another ChatGPT account"])
  case plan(value) {
    "" -> name
    plan -> name <> " (" <> plan <> ")"
  }
}

/// Marks the account whose access token the server rejected as needing
/// sign-in, so the next turn picks a sibling or asks for /login instead of
/// replaying a revoked token. The account keeps its place in every profile
/// and signing in again clears the mark. Returns the account's email, or
/// `""` when none is recorded.
pub fn revoke(stored: credentials.Stored(Account)) -> Result(String, String) {
  use _ <- result.map(credentials.refuse(stored))
  email(credentials.value(stored))
}

pub fn explicit(home: String, profile: String) -> Bool {
  case profile {
    "" -> True
    _ ->
      credentials.profile(home, profile, {
        let present =
          decode.one_of(
            decode.map(decode.optional(decode.string), option.is_some),
            [decode.success(True)],
          )
        use pin <- decode.optional_field("accountId", False, present)
        use rotation <- decode.optional_field("accountIds", False, present)
        decode.success(pin || rotation)
      })
      |> result.unwrap(False)
  }
}
