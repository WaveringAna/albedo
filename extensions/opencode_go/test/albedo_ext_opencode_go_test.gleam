//// The sign-in and message-cache unit tests use albedo's shared test helpers or
//// another extension, so they stay in albedo's
//// `test/albedo/assembly/composition/providers/opencode_go_sign_in_test.gleam`.

import albedo_ext_opencode_go/accounts
import albedo_ext_opencode_go/catalog
import albedo_ext_opencode_go/wire
import albedo_file
import albedo_sdk/key_environment
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import gleeunit/should

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn selection_preserves_an_oauth_refresh_transport_error_test() -> Nil {
  let home =
    "/tmp/albedo-opencode-refresh-" <> bit_array.base16_encode(random_bytes(12))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let assert Ok(Nil) =
    albedo_file.write(albedo_file.join(home, "creds.json"), <<
      "{\"accounts\":{\"opencode-go\":{\"type\":\"oauth\",\"access\":\"stale\",\"refresh\":\"refresh\",\"accountId\":\"example\",\"server\":\"not-a-url\"}}}":utf8,
    >>)
  let assert Ok(Nil) =
    albedo_file.write(albedo_file.join(home, "config.json"), <<
      "{\"model\":\"test\",\"extension\":\"opencode-go\",\"protocol\":\"chat_completions\"}",
    >>)
  let selected = accounts.select(home, "", "test", key_environment.empty())
  let assert Ok(Nil) = albedo_file.delete_tree(home)
  let assert Error(reason) = selected
  assert string.starts_with(reason, "could not reach endpoint")
  Nil
}

@external(erlang, "crypto", "strong_rand_bytes")
fn random_bytes(count: Int) -> BitArray

/// The gateway's own /models rows name the api each model is served on:
/// `recommended_api` first, then the model's only `api` key. Rows naming
/// neither are left out, and entries that are not strings are dropped so an
/// unexpected value never crashes decoding.
pub fn apis_read_the_recommended_api_first_then_the_only_api_key_test() -> Nil {
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"subq-savant-1.4-free\",\"recommended_api\":\"messages\",\"api\":{\"responses\":{}}},{\"id\":\"minimax-m4\",\"api\":{\"chat-completions\":{},\"messages\":{}}},{\"id\":\"plain\"},{\"id\":\"named\",\"recommended_api\":\" \",\"api\":{\"gemini\":{}}}]}",
    )
  // `subq-savant-1.4-free` recommends `messages` while its only api key is
  // `responses`, so the answer shows which of the two is read. `named`
  // recommends nothing but names one api, so that key answers. A row that
  // names several without recommending one is left out rather than guessed,
  // and its model falls back to its name.
  assert catalog.apis(body)
    == [
      #("subq-savant-1.4-free", "messages"),
      #("named", "gemini"),
    ]
}

/// A model's route follows the api its gateway publishes for it, not what its
/// name looks like. A name it publishes no api albedo reads falls back to the
/// name table.
pub fn a_published_api_chooses_the_route_test() -> Nil {
  [
    #("glm-5.3", "responses", wire.ResponsesRoute),
    #("gpt-6", "chat-completions", wire.ChatRoute),
    #("claude-sonnet-5", "messages", wire.MessagesRoute),
    #("gemini-3-pro", "gemini", wire.GeminiRoute),
    #("minimax-m4", "generate-content", wire.GeminiRoute),
    #("glm-5.3", "Chat-Completions", wire.ChatRoute),
    #("glm-5.3", "anthropic", wire.MessagesRoute),
    #("gpt-6", "some-new-api", wire.ResponsesRoute),
    #("deepseek-v4.1-flash", " ", wire.ChatRoute),
  ]
  |> list.each(fn(entry) {
    wire.route_for(entry.0, Some(entry.1)) |> should.equal(entry.2)
  })
  // No published api at all: the name table answers.
  wire.route_for("subq-savant-1.4-free", None)
  |> should.equal(wire.ResponsesRoute)
  wire.route_for("deepseek-v4.1-flash", None) |> should.equal(wire.ChatRoute)
}
