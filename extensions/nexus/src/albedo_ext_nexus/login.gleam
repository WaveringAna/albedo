//// signs in through the nexus CLI. its approval page opens on any machine and the
//// code shown there is pasted back here.

import albedo_ext_nexus/accounts
import albedo_ext_nexus/cli
import albedo_ports
import albedo_process/local
import albedo_sdk/credential_store
import albedo_sdk/helper_port
import albedo_sdk/host_resources
import albedo_sdk/oauth
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "nexus"

const exchange_timeout_ms = 120_000

const max_pasted_bytes = 4096

type Running {
  Running(helper: helper_port.Helper, events: Subject(Event))
}

type Event {
  Event(Dynamic)
  Exited
}

fn slot(state: String) -> local.Key(String, Running) {
  local.key("albedo_ext_nexus/login", state)
}

fn dyn(value: a) -> Dynamic {
  credential_store.to_dynamic(value)
}

pub fn login() -> oauth.Login {
  login_with(accounts.fetch)
}

/// The sign-in, reading the first profile's model with `fetch`.
pub fn login_with(fetch: accounts.Fetch) -> oauth.Login {
  oauth.Login(
    provider_name,
    "Fireworks",
    "signs in through the nexus CLI and stores its Fireworks key",
    oauth.ModelWithCatalog(fn(_home, credential) {
      first_profile(fetch, credential)
    }),
    provider_name,
    oauth.Paste,
    authorize,
    exchange,
    account,
    None,
    None,
  )
}

fn authorize(grant: oauth.Grant) -> Result(String, String) {
  use cli_path <- result.try(cli.locate())
  let events = process.new_subject()
  let env = [#("NEXUS_CLI", cli_path), #("HOME", cli.os_home())]
  use helper <- result.try(
    helper_port.open(
      host_resources.PythonScript(
        "runtime/services/albedo_nexus_login.py",
        "nexus-login",
        env,
        [albedo_ports.Line(65_536)],
      ),
      fn(line) { forward(line, events) },
    ),
  )
  local.put(slot(grant.state), Running(helper, events))
  await_url(grant.state, helper, events)
}

fn forward(line: String, events: Subject(Event)) -> Nil {
  case json.parse(line, decode.dynamic) {
    Ok(value) ->
      case text_field(value, "type") {
        Ok("exited") -> process.send(events, Exited)
        Ok(_) -> process.send(events, Event(value))
        Error(_) -> Nil
      }
    Error(_) -> Nil
  }
}

fn text_field(value: Dynamic, field: String) -> Result(String, Nil) {
  decode.run(value, decode.at([field], decode.string))
  |> result.replace_error(Nil)
}

fn await_url(
  state: String,
  helper: helper_port.Helper,
  events: Subject(Event),
) -> Result(String, String) {
  case process.receive_forever(events) {
    Event(value) -> {
      let url = text_field(value, "url")
      let reason =
        text_field(value, "error")
        |> result.unwrap("the nexus CLI could not start the sign-in")
      case text_field(value, "type"), url {
        Ok("authorize_url"), Ok(url) if url != "" -> Ok(url)
        Ok("failed"), _ -> refuse(state, helper, reason)
        _, _ -> await_url(state, helper, events)
      }
    }
    Exited ->
      refuse(
        state,
        helper,
        "the nexus CLI exited before printing a sign-in link",
      )
  }
}

fn refuse(
  state: String,
  helper: helper_port.Helper,
  reason: String,
) -> Result(String, String) {
  let _taken = local.take(slot(state))
  helper_port.kill(helper)
  Error(reason)
}

fn exchange(
  grant: oauth.Grant,
  code: String,
  progress: fn(String) -> Nil,
) -> Result(Dict(String, Dynamic), String) {
  let code = string.trim(code)
  use <- bool.guard(
    when: code == "" || string.code_unit_size(code) > max_pasted_bytes,
    return: Error("paste the code the sign-in page shows"),
  )
  use active <- result.try(case local.take(slot(grant.state)) {
    Some(active) -> Ok(active)
    None -> Error("the nexus sign-in is no longer running")
  })
  progress("handing the code to the nexus CLI")
  let answered =
    helper_port.call(
      active.helper,
      [#("op", json.string("code")), #("code", json.string(code))],
      exchange_timeout_ms,
    )
  helper_port.close(active.helper)
  use _ <- result.try(answered)
  progress("reading the key the nexus CLI stored")
  use held <- result.try(cli.held_fresh())
  let key = held.key
  let account = held.account
  Ok(
    dict.from_list([
      #("type", dyn("key")),
      #("apiKey", dyn(key)),
      #("endpoint", dyn(cli.endpoint)),
      #("label", dyn(account.label)),
      #("userName", dyn(account.user)),
      #("source", dyn("cli")),
    ]),
  )
}

/// The first model the new key's endpoint lists, over the Responses API
/// Fireworks serves.
fn first_profile(
  fetch: accounts.Fetch,
  credential: Dynamic,
) -> Option(#(String, String)) {
  let endpoint =
    text_field(credential, "endpoint")
    |> result.unwrap("")
    |> accounts.endpoint
  let key = text_field(credential, "apiKey") |> result.unwrap("")
  accounts.listed(fetch, endpoint, key)
  |> result.try(fn(ids) { list.first(ids) |> result.replace_error("") })
  |> result.map(fn(model) { #(model, "responses") })
  |> option.from_result
}

fn account(credential: Dynamic) -> oauth.Account {
  let user =
    text_field(credential, "userName") |> result.unwrap("") |> string.trim
  let label =
    text_field(credential, "label") |> result.unwrap("") |> string.trim
  let id = case user {
    "" -> "cli:nexus"
    user -> "cli:" <> user
  }
  let name = case label {
    "" -> "Fireworks (nexus CLI)"
    label -> label
  }
  oauth.Account(
    ..oauth.account(
      id: id,
      label: name,
      detail: "Fireworks router models, key from the nexus CLI",
      selected: False,
    ),
    email: None,
    expires_at: cli_expiry(credential, user),
  )
}

/// The CLI's expiry for its current key, for a key saved from the CLI for the
/// same user at the Fireworks endpoint. A pasted key, or one for another user,
/// has none.
fn cli_expiry(credential: Dynamic, user: String) -> Option(String) {
  let from_cli = text_field(credential, "source") == Ok("cli")
  let official =
    text_field(credential, "endpoint")
    |> result.map(accounts.endpoint)
    == Ok(accounts.endpoint(cli.endpoint))
  case from_cli && official && user != "" {
    True -> cli.expires_at(user)
    False -> None
  }
}
