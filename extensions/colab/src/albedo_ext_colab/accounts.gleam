//// Colab selects its selected account, then the first. It never establishes
//// model-session affinity and shares Google's locked renewal with Antigravity.

import albedo_sdk/credentials
import albedo_sdk/google_oauth
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string

pub type Account {
  Account(tokens: google_oauth.Tokens, email: String)
}

const signed_out =
  "Google Colab is not authenticated; run /login and add a Google Colab account"

fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.field("type", decode.string)
  use tokens <- decode.then(google_oauth.decoder())
  use email <- decode.optional_field("email", "", decode.string)
  case kind {
    "oauth" -> decode.success(Account(tokens, email))
    _ -> decode.failure(Account(tokens, email), "Google OAuth account")
  }
}

fn identity(account: Account) -> String {
  case account.email {
    "" -> "refresh:" <> account.tokens.refresh
    email -> "email:" <> string.lowercase(email)
  }
}

pub fn app() -> google_oauth.App {
  google_oauth.App(
    "Google Colab",
    "764086051850-6qr4p6gpi6hn506pt8ejuq83di341hur.apps.googleusercontent.com",
    "d-FL95Q19q7MQmFpd7hHD0Ty",
    "https://oauth2.googleapis.com/token",
  )
}

pub fn signed_in(home: String) -> Result(#(String, String), String) {
  use accounts <- result.try(credentials.accounts(
    home,
    "google-colab",
    decoder(),
  ))
  let selected = list.filter(accounts, credentials.selected)
  use account <- result.try(
    list.first(list.append(selected, accounts))
    |> result.replace_error(signed_out),
  )
  use fresh <- result.try(
    google_oauth.renew(
      app(),
      account,
      decoder(),
      identity,
      fn(value) { value.tokens },
      fn(value, tokens) { Account(..value, tokens: tokens) },
      fn(value) {
        case value.tokens.access != "" && value.tokens.refresh != "" {
          True -> Ok(Nil)
          False -> Error(signed_out)
        }
      },
    ),
  )
  let value = credentials.value(fresh)
  Ok(#(value.tokens.access, value.email))
}
