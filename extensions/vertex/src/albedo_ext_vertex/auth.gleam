//// Google Application Default Credentials for Vertex AI: a service-account
//// key (signs its own JWT) or a refresh-token credential (a user or
//// workforce-federated login). No browser flow: both are already
//// authorized before albedo runs.

import albedo_clock
import albedo_file
import albedo_http/buffered
import albedo_jwt
import albedo_process/memo
import albedo_sdk/credentials
import albedo_sdk/http
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Credentials {
  ServiceAccount(client_email: String, private_key: String, token_uri: String)
  RefreshToken(
    client_id: String,
    client_secret: String,
    refresh_token: String,
    token_uri: String,
    // STS's token-exchange endpoint (the workforce-federated shape) takes
    // client credentials as HTTP Basic, not body fields; Google's own
    // oauth2.googleapis.com token endpoint takes the body fields.
    basic_auth: Bool,
  )
}

const default_token_uri = "https://oauth2.googleapis.com/token"

const cloud_platform_scope = "https://www.googleapis.com/auth/cloud-platform"

type Raw {
  Raw(
    private_key: String,
    client_email: String,
    client_id: String,
    client_secret: String,
    refresh_token: String,
    token_uri: String,
    token_url: String,
  )
}

pub fn load(path: String) -> Result(Credentials, String) {
  use text <- result.try(
    albedo_file.read(path)
    |> result.try(bit_array.to_string)
    |> result.replace_error("could not read Vertex credentials at " <> path),
  )
  from_text(text)
}

/// The pure half of `load`: a credential JSON document, without touching
/// disk. Branches on which fields are present, not on a literal `type`, so
/// both `authorized_user` and Workforce Federation's
/// `external_account_authorized_user` resolve the same way.
pub fn from_text(text: String) -> Result(Credentials, String) {
  use raw <- result.try(
    json.parse(text, raw_decoder())
    |> result.replace_error("invalid Vertex credentials JSON"),
  )
  let token_uri = case raw.token_uri, raw.token_url {
    "", "" -> default_token_uri
    "", url -> url
    uri, _ -> uri
  }
  case raw.private_key, raw.client_email {
    "", _ | _, "" ->
      case raw.refresh_token, raw.client_id, raw.client_secret {
        "", _, _ | _, "", _ | _, _, "" ->
          Error(
            "Vertex credentials are neither a service-account key nor a refresh-token credential",
          )
        refresh_token, client_id, client_secret ->
          Ok(RefreshToken(
            client_id,
            client_secret,
            refresh_token,
            token_uri,
            basic_auth: raw.token_url != "",
          ))
      }
    private_key, client_email ->
      Ok(ServiceAccount(client_email, private_key, token_uri))
  }
}

fn raw_decoder() -> decode.Decoder(Raw) {
  use private_key <- decode.optional_field("private_key", "", decode.string)
  use client_email <- decode.optional_field("client_email", "", decode.string)
  use client_id <- decode.optional_field("client_id", "", decode.string)
  use client_secret <- decode.optional_field("client_secret", "", decode.string)
  use refresh_token <- decode.optional_field("refresh_token", "", decode.string)
  use token_uri <- decode.optional_field("token_uri", "", decode.string)
  use token_url <- decode.optional_field("token_url", "", decode.string)
  decode.success(Raw(
    private_key,
    client_email,
    client_id,
    client_secret,
    refresh_token,
    token_uri,
    token_url,
  ))
}

/// Reuses an access token until shortly before its reported expiry.
pub fn access_token(creds: Credentials) -> Result(String, String) {
  let cache = memo.new("vertex/access-token", decode.string)
  let material = case creds {
    ServiceAccount(email, private_key, uri) -> [
      "service",
      email,
      private_key,
      uri,
    ]
    RefreshToken(id, secret, refresh, uri, basic) -> [
      case basic {
        True -> "basic"
        False -> "refresh"
      },
      id,
      secret,
      refresh,
      uri,
    ]
  }
  let key =
    material
    |> json.array(json.string)
    |> json.to_string
    |> credentials.fingerprint
  case memo.get(cache, key) {
    Ok(token) -> Ok(token)
    Error(Nil) -> {
      let started = albedo_clock.system_ms()
      use #(token, expires_in) <- result.map(mint(creds))
      case expires_in > 60 {
        True ->
          memo.put_until(
            cache,
            key,
            token,
            started + { expires_in - 60 } * 1000,
          )
        False -> Nil
      }
      token
    }
  }
}

fn mint(creds: Credentials) -> Result(#(String, Int), String) {
  case creds {
    ServiceAccount(client_email, private_key, token_uri) ->
      service_account_token(client_email, private_key, token_uri)
    RefreshToken(client_id, client_secret, refresh_token, token_uri, basic_auth) -> {
      let fields = [
        #("grant_type", "refresh_token"),
        #("refresh_token", refresh_token),
      ]
      case basic_auth {
        True ->
          post_for_token_as(
            token_uri,
            fields,
            Some(basic_header(client_id, client_secret)),
          )
        False ->
          post_for_token_as(
            token_uri,
            [
              #("client_id", client_id),
              #("client_secret", client_secret),
              ..fields
            ],
            None,
          )
      }
    }
  }
}

fn service_account_token(
  client_email: String,
  private_key: String,
  token_uri: String,
) -> Result(#(String, Int), String) {
  let now = albedo_clock.system_seconds()
  let claims =
    json.object([
      #("iss", json.string(client_email)),
      #("scope", json.string(cloud_platform_scope)),
      #("aud", json.string(token_uri)),
      #("iat", json.int(now)),
      #("exp", json.int(now + 3600)),
    ])
  use assertion <- result.try(
    albedo_jwt.rs256(claims:, private_key_pem: private_key)
    |> result.replace_error("invalid Vertex service-account private key"),
  )
  post_for_token_as(
    token_uri,
    [
      #("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
      #("assertion", assertion),
    ],
    None,
  )
}

fn basic_header(client_id: String, client_secret: String) -> String {
  "Basic "
  <> bit_array.base64_encode(
    bit_array.from_string(client_id <> ":" <> client_secret),
    True,
  )
}

fn post_for_token_as(
  token_uri: String,
  fields: List(#(String, String)),
  authorization: Option(String),
) -> Result(#(String, Int), String) {
  let headers = case authorization {
    Some(value) -> [#("authorization", value)]
    None -> []
  }
  use #(status, response) <- result.try(
    http.post_form(
      token_uri,
      headers,
      fields,
      buffered.Timeouts(30_000, 10_000),
    )
    |> result.map_error(fn(reason) { "Vertex token request failed: " <> reason }),
  )
  case status {
    200 ->
      json.parse_bits(response, {
        use token <- decode.field("access_token", decode.string)
        use expires <- decode.optional_field("expires_in", 0, decode.int)
        decode.success(#(token, expires))
      })
      |> result.replace_error("Vertex token response had no access_token")
    _ -> Error(http.failure("Vertex token request", status, response))
  }
}
