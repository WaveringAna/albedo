//// Shared Google token renewal. The SDK rereads and merges under its lock;
//// each product supplies its own account decoder, identity and required fields.

import albedo_clock
import albedo_http/buffered
import albedo_sdk/credentials
import albedo_sdk/http
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type App {
  App(name: String, client_id: String, client_secret: String, token_url: String)
}

pub type Tokens {
  Tokens(access: String, refresh: String, expires: Option(Int))
}

/// Decode stored access, refresh, and expiry fields. Missing or non-string
/// tokens become empty strings. Missing expiry becomes `Some(0)`; a malformed
/// expiry becomes `None`, which renewal rejects.
pub fn decoder() -> decode.Decoder(Tokens) {
  use access <- decode.optional_field(
    "access",
    "",
    decode.one_of(decode.string, [decode.success("")]),
  )
  use refresh <- decode.optional_field(
    "refresh",
    "",
    decode.one_of(decode.string, [decode.success("")]),
  )
  use expires <- decode.optional_field(
    "expires",
    Some(0),
    decode.one_of(decode.map(decode.int, Some), [decode.success(None)]),
  )
  decode.success(Tokens(access, refresh, expires))
}

fn patch(tokens: Tokens) -> json.Json {
  json.object([
    #("access", json.string(tokens.access)),
    #("refresh", json.string(tokens.refresh)),
    #("expires", json.int(option.unwrap(tokens.expires, 0))),
  ])
}

fn fresh(tokens: Tokens) -> Bool {
  tokens.access != ""
  && tokens.refresh != ""
  && option.unwrap(tokens.expires, 0) > albedo_clock.system_ms() + 60_000
}

/// Validate the account and reuse tokens with more than 60 seconds remaining.
/// Otherwise reread and refresh a saved account under the credential lock.
/// Provider callbacks own decoding, identity, token replacement, and validation.
/// Reject changed refresh material and invalid expiry. Only token fields are
/// persisted, preserving other account metadata. Expiry uses Unix milliseconds.
pub fn renew(
  app: App,
  account: credentials.Stored(a),
  decoder: decode.Decoder(a),
  identity: fn(a) -> String,
  tokens: fn(a) -> Tokens,
  replace: fn(a, Tokens) -> a,
  validate: fn(a) -> Result(Nil, String),
) -> Result(credentials.Stored(a), String) {
  use _ <- result.try(validate(credentials.value(account)))
  let previous = tokens(credentials.value(account))
  use _ <- result.try(valid_expiry(app, previous))
  case fresh(previous) {
    True -> Ok(account)
    False ->
      case renewed(app, account, decoder, identity, tokens, replace, validate) {
        Error(reason) -> {
          // A refused refresh token cannot recover without a new sign-in.
          let _refused = case reason == refused(app) {
            True -> credentials.refuse(account)
            False -> Ok(Nil)
          }
          Error(reason)
        }
        ready -> ready
      }
  }
}

/// What a refresh the token endpoint definitively refused returns.
fn refused(app: App) -> String {
  app.name <> " sign-in was refused; run /login to sign in again"
}

fn renewed(
  app: App,
  account: credentials.Stored(a),
  decoder: decode.Decoder(a),
  identity: fn(a) -> String,
  tokens: fn(a) -> Tokens,
  replace: fn(a, Tokens) -> a,
  validate: fn(a) -> Result(Nil, String),
) -> Result(credentials.Stored(a), String) {
  let previous = tokens(credentials.value(account))
  credentials.renew(
    account,
    decoder,
    identity,
    fn(value) { patch(tokens(value)) },
    fn(current) {
      use _ <- result.try(validate(current))
      let current_tokens = tokens(current)
      use _ <- result.try(valid_expiry(app, current_tokens))
      case fresh(current_tokens) {
        True -> Ok(current)
        False -> {
          // A new refresh secret on a still-stale record is replacement,
          // rather than the result of a successful concurrent refresh.
          use _ <- result.try(case current_tokens.refresh == previous.refresh {
            True -> Ok(Nil)
            False -> Error("credential changed during refresh")
          })
          use updated <- result.map(refresh(app, current_tokens))
          replace(current, updated)
        }
      }
    },
  )
}

fn valid_expiry(app: App, tokens: Tokens) -> Result(Nil, String) {
  case tokens.expires {
    Some(_) -> Ok(Nil)
    None -> Error("stored " <> app.name <> " credential is invalid")
  }
}

fn refresh(app: App, previous: Tokens) -> Result(Tokens, String) {
  use _ <- result.try(case previous.access != "" && previous.refresh != "" {
    True -> Ok(Nil)
    False -> Error("stored " <> app.name <> " credential is invalid")
  })
  use #(status, body) <- result.try(
    http.retrying(
      fn() {
        http.post_form(
          app.token_url,
          [#("accept", "application/json")],
          [
            #("client_id", app.client_id),
            #("client_secret", app.client_secret),
            #("refresh_token", previous.refresh),
            #("grant_type", "refresh_token"),
          ],
          buffered.Timeouts(15_000, 10_000),
        )
      },
      albedo_clock.sleep,
    )
    |> result.replace_error(app.name <> " token refresh failed"),
  )
  use _ <- result.try(case status {
    200 -> Ok(Nil)
    _ ->
      case credentials.refused(status, body) {
        True -> Error(refused(app))
        False ->
          Error(
            app.name
            <> " token refresh failed ("
            <> int.to_string(status)
            <> ")",
          )
      }
  })
  let response = {
    use access <- decode.field("access_token", decode.string)
    use lifetime <- decode.field("expires_in", decode.int)
    use refresh <- decode.optional_field("refresh_token", "", decode.string)
    decode.success(#(access, lifetime, refresh))
  }
  use #(access, lifetime, rotated) <- result.try(
    json.parse_bits(body, response)
    |> result.replace_error(app.name <> " token refresh response is invalid"),
  )
  case access != "" && lifetime > 0 {
    False -> Error(app.name <> " token refresh response is incomplete")
    True ->
      Ok(Tokens(
        access,
        case rotated {
          "" -> previous.refresh
          _ -> rotated
        },
        Some(albedo_clock.system_ms() + lifetime * 1000 - 300_000),
      ))
  }
}

/// Browser sign-in exchanges share HTTP transport, while the two products
/// retain their own scopes, email lookup and provisioning steps.
pub fn exchange(
  app: App,
  code: String,
  redirect: String,
) -> Result(Tokens, String) {
  use #(status, body) <- result.try(http.post_form(
    app.token_url,
    [],
    [
      #("client_id", app.client_id),
      #("client_secret", app.client_secret),
      #("code", code),
      #("grant_type", "authorization_code"),
      #("redirect_uri", redirect),
    ],
    buffered.Timeouts(30_000, 10_000),
  ))
  use _ <- result.try(case status {
    200 -> Ok(Nil)
    _ -> Error(http.failure(app.name <> " token exchange", status, body))
  })
  use #(access, refresh, lifetime) <- result.try(
    json.parse_bits(body, {
      use access <- decode.optional_field("access_token", "", decode.string)
      use refresh <- decode.optional_field("refresh_token", "", decode.string)
      use lifetime <- decode.optional_field("expires_in", 0, decode.int)
      decode.success(#(access, refresh, lifetime))
    })
    |> result.replace_error(app.name <> " token exchange response is invalid"),
  )
  case access != "", refresh != "" && lifetime > 0 {
    True, True ->
      Ok(Tokens(
        access,
        refresh,
        Some(albedo_clock.system_ms() + lifetime * 1000 - 300_000),
      ))
    True, False -> Error("no refresh token received; sign in again")
    False, _ -> Error(app.name <> " token exchange response is incomplete")
  }
}

/// GET user information with the bearer token and return its lowercase email.
/// Any transport, status, or decoding failure returns an empty string.
pub fn email(url: String, access: String) -> String {
  case
    http.get(
      url,
      [#("authorization", "Bearer " <> access)],
      buffered.Timeouts(30_000, 10_000),
    )
  {
    Ok(#(200, body)) ->
      json.parse_bits(body, decode.at(["email"], decode.string))
      |> result.map(string.lowercase)
      |> result.unwrap("")
    _ -> ""
  }
}
