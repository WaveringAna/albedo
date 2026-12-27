// OAuth callback races, state validation, and fixed-port contention are timing-sensitive and cannot be scripted as an E2E model turn.
import albedo/support/scratch
import albedo/support/uuid
import albedo_bytes/ids
import albedo_clock
import albedo_ext_codex
import albedo_ext_codex/catalog
import albedo_http
import albedo_http/buffered
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/auth_accounts
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/key_environment
import albedo_sdk/network
import albedo_sdk/oauth
import albedo_sdk/oauth_flows
import albedo_sdk/oauth_page
import albedo_sdk/profiles
import albedo_web/etag
import gleam/bit_array
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

fn fake(callback: oauth.Callback) -> oauth.Login {
  oauth.Login(
    "fake",
    "add fake account",
    "",
    oauth.Model,
    "fake-accounts",
    callback,
    fn(grant) {
      Ok(
        "https://auth.example/authorize?"
        <> uri.query_to_string([
          #("redirect_uri", grant.redirect),
          #("state", grant.state),
        ]),
      )
    },
    fn(_grant, code, progress) {
      progress("provisioning " <> code)
      case code {
        "bad" -> Error("exchange rejected")
        _ ->
          Ok(
            dict.from_list([
              #("type", dynamic.string("oauth")),
              #("access", dynamic.string("access-" <> code)),
              #("email", dynamic.string(code <> "@example.com")),
            ]),
          )
      }
    },
    fn(credential) {
      let email =
        decode.run(credential, decode.at(["email"], decode.string))
        |> result.unwrap("")
      let selected =
        decode.run(credential, decode.at(["selected"], decode.bool))
        |> result.unwrap(False)
      oauth.Account(
        ..oauth.account(email, email, "fake account", selected),
        email: option.Some(email),
      )
    },
    None,
    None,
  )
}

fn ephemeral() -> oauth.Login {
  fake(oauth.Callback("127.0.0.1", 0, "/cb", [0]))
}

fn query(url: String) -> List(#(String, String)) {
  let assert Ok(parsed) = uri.parse(url)
  let assert Ok(pairs) = uri.parse_query(option.unwrap(parsed.query, ""))
  pairs
}

fn start(
  flows: oauth_flows.Service,
  home: String,
  login: oauth.Login,
) -> #(String, String) {
  start_as(flows, home, login, oauth_flows.Browser)
}

fn start_as(
  flows: oauth_flows.Service,
  home: String,
  login: oauth.Login,
  kind: oauth_flows.Flow,
) -> #(String, String) {
  let id = uuid.v7()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "fake",
      "fake",
      Some(login),
      None,
      "{\"provider\":\"fake\"}",
      kind,
      fn() { None },
    )
  #(id, flow)
}

/// Sign in to the fake provider with `code` through a pasted redirect, the
/// first profile offered as `first`, and return the completed flow.
fn sign_in(
  flows: oauth_flows.Service,
  home: String,
  code: String,
  first: Option(#(String, String)),
) -> String {
  sign_in_using(flows, home, ephemeral(), code, first)
}

fn sign_in_using(
  flows: oauth_flows.Service,
  home: String,
  login: oauth.Login,
  code: String,
  first: Option(#(String, String)),
) -> String {
  let id = uuid.v7()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      login.provider,
      login.provider,
      Some(login),
      None,
      login.provider,
      oauth_flows.Browser,
      fn() { first },
    )
  let assert Ok(state) = list.key_find(query(field(flow, "url")), "state")
  let assert Ok(_) =
    oauth_flows.input_identified(
      flows,
      home,
      id,
      etag.strong(flow),
      "http://127.0.0.1:9/cb?code=" <> code <> "&state=" <> state,
      [login],
    )
  settle(flows, home, id, login, soon())
}

fn config(home: String) -> dynamic.Dynamic {
  let assert Ok(bytes) = read_file(home <> "/config.json")
  let assert Ok(config) = json.parse_bits(bytes, decode.dynamic)
  config
}

fn profile_ids(home: String, name: String) -> Result(List(String), Nil) {
  decode.run(
    config(home),
    decode.at(["providers", name, "accountIds"], decode.list(decode.string)),
  )
  |> result.replace_error(Nil)
}

fn account_ids(flow: String) -> List(String) {
  let assert Ok(ids) =
    json.parse(
      flow,
      decode.at(["accounts"], decode.list(decode.at(["id"], decode.string))),
    )
  ids
}

/// A first model sign-in creates its extension's profile under a free name
/// and makes it the default; later sign-ins join every rotating or automatic
/// profile of the extension, and leave pinned and keyed profiles alone.
pub fn a_model_sign_in_joins_its_service_profiles_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ =
    write_file(
      home <> "/config.json",
      "{\"providers\":{\"fake\":{\"extension\":\"openai\",\"model\":\"m\",\"protocol\":\"responses\"}}}",
    )
  let flows = service()
  let first =
    sign_in(flows, home, "one", Some(#("fake-model", "chat_completions")))
  assert field(first, "state") == "complete"
  let assert [one] = account_ids(first)
  assert profile_ids(home, "fake-2") == Ok([one])
  assert decode.run(config(home), decode.at(["active"], decode.string))
    == Ok("fake-2")
  assert decode.run(
      config(home),
      decode.at(["providers", "fake-2", "model"], decode.string),
    )
    == Ok("fake-model")
  // The new account is named by its email.
  let assert Ok(snapshot) =
    auth_accounts.auth_snapshot(home, [ephemeral()], key_environment.empty())
  let assert Ok([#(label, email, needs)]) =
    json.parse(
      snapshot,
      decode.at(
        ["accounts"],
        decode.list({
          use label <- decode.field("label", decode.string)
          use email <- decode.field("email", decode.optional(decode.string))
          use needs <- decode.field("needs_sign_in", decode.bool)
          decode.success(#(label, email, needs))
        }),
      ),
    )
  assert #(label, email, needs)
    == #("one@example.com", Some("one@example.com"), False)
  // A pinned and a keyed profile of the same service, and an automatic one.
  let _ =
    write_file(
      home <> "/config.json",
      "{\"active\":\"fake-2\",\"providers\":{"
        <> "\"fake-2\":{\"extension\":\"fake\",\"model\":\"m\",\"protocol\":\"chat_completions\",\"accountIds\":[\""
        <> one
        <> "\"]},"
        <> "\"pinned\":{\"extension\":\"fake\",\"model\":\"m\",\"protocol\":\"chat_completions\",\"accountId\":\""
        <> one
        <> "\"},"
        <> "\"keyed\":{\"extension\":\"fake\",\"model\":\"m\",\"protocol\":\"chat_completions\",\"apiKey\":\"k\"},"
        <> "\"plain\":{\"extension\":\"fake\",\"model\":\"m\",\"protocol\":\"chat_completions\"}}}",
    )
  let second = sign_in(flows, home, "two", None)
  let assert [two] = account_ids(second)
  assert profile_ids(home, "fake-2") == Ok([one, two])
  assert profile_ids(home, "plain") == Ok([one, two])
  assert profile_ids(home, "pinned") == Error(Nil)
  assert profile_ids(home, "keyed") == Error(Nil)
  assert decode.run(
      config(home),
      decode.at(["providers", "pinned", "accountId"], decode.string),
    )
    == Ok(one)
  // Signing in again to an account keeps its id and every list as it was.
  let again = sign_in(flows, home, "two", None)
  assert account_ids(again) == [two]
  assert profile_ids(home, "fake-2") == Ok([one, two])
  scratch.cleanup(root)
}

/// A fresh home has no saved account to select while OAuth is committing.
pub fn first_chatgpt_sign_in_and_repeat_sign_in_repair_the_profile_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let assert [codex] = extension.logins([albedo_ext_codex.extension()])
  let login =
    oauth.Login(..codex, callback: ephemeral().callback, exchange: fn(_, _, _) {
      Ok(
        dict.from_list([
          #("type", dynamic.string("oauth")),
          #("access", dynamic.string("fixture")),
          #("accountId", dynamic.string("workspace")),
          #("accountUserId", dynamic.string("user")),
        ]),
      )
    })
  // Prime only the HTTP cache. The ordinary catalog filters out this account
  // until its credential is committed.
  let assert Ok(_) =
    catalog.refresh_at(
      home,
      "fixture",
      "workspace",
      0,
      albedo_clock.system_ms(),
      fn(url, _) {
        let body = case string.starts_with(url, "https://registry.npmjs.org/") {
          True -> "{\"version\":\"1.2.3\"}"
          False ->
            "{\"models\":[{\"slug\":\"fixture-model\",\"visibility\":\"list\"}]}"
        }
        Ok(catalog.Response(200, [], <<body:utf8>>))
      },
    )
  let flows = service()
  let completed = sign_in_using(flows, home, login, "one", None)
  let assert [id] = account_ids(completed)
  let assert Ok(profile) = profiles.active(home)
  assert #(profile.name, profile.model, profile.account_ids)
    == #("codex", "fixture-model", Some([id]))
  let _ = write_file(home <> "/config.json", "{}")
  assert profiles.active(home) == Error(profiles.NotConfigured)
  let repaired = sign_in_using(flows, home, login, "two", None)
  assert account_ids(repaired) == [id]
  assert profiles.active(home) == Ok(profile)
  scratch.cleanup(root)
}

fn field(flow: String, key: String) -> String {
  let assert Ok(value) =
    json.parse(flow, decode.field(key, decode.string, decode.success))
  value
}

fn failure(flow: String) -> #(String, String) {
  let assert Ok(value) =
    json.parse(
      flow,
      decode.at(["failure"], {
        use code <- decode.field("code", decode.string)
        use detail <- decode.field("detail", decode.string)
        decode.success(#(code, detail))
      }),
    )
  value
}

/// The flow once it leaves waiting and exchanging, or as it stands when
/// `deadline` passes.
fn settle(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
  deadline: Int,
) -> String {
  poll.settle_by(
    deadline,
    20,
    fn() {
      let assert Ok(flow) = oauth_flows.get_identified(flows, home, id, [login])
      flow
    },
    fn(flow) {
      case field(flow, "state") {
        "waiting" | "exchanging" -> False
        _ -> True
      }
    },
  )
}

/// A deadline for `settle`: a loaded host can stretch the exchange well past
/// its usual few milliseconds.
fn soon() -> Int {
  albedo_clock.monotonic_ms() + 30_000
}

pub fn a_pasted_redirect_races_the_callback_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let assert Ok(state) = list.key_find(query(field(flow, "url")), "state")
  let assert Ok(_) =
    oauth_flows.input_identified(
      flows,
      home,
      id,
      etag.strong(flow),
      "http://127.0.0.1:9/cb?code=cy&state=" <> state,
      [login],
    )
  let complete = settle(flows, home, id, login, soon())
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "cy@example.com"
  // Terminal outcome remains durable after the flow process has stopped.
  let assert Ok(retained) = oauth_flows.get_identified(flows, home, id, [login])
  assert retained == complete
  let assert Ok(snapshot) =
    auth_accounts.auth_snapshot(home, [login], key_environment.empty())
  let assert Ok([provider_kind]) =
    json.parse(
      snapshot,
      decode.at(["providers"], decode.list(decode.at(["kind"], decode.string))),
    )
  assert provider_kind == "model"
  let assert Ok([account_kind]) =
    json.parse(
      snapshot,
      decode.at(["accounts"], decode.list(decode.at(["kind"], decode.string))),
    )
  assert account_kind == "model"
  scratch.cleanup(root)
}

/// A paste the sign-in cannot take, such as another attempt's `code#state`,
/// does not end it: the flow says why and waits for another, and the
/// address its redirect ended on then completes it.
pub fn a_paste_the_sign_in_cannot_take_asks_for_another_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let asked = paste_again(flows, home, id, login, flow, "cy#not-this-state")
  assert field(asked, "state") == "waiting"
  assert string.contains(field(asked, "progress"), "another sign-in's")
  assert auth_accounts.accounts(home, login) == []
  let assert Ok(state) = list.key_find(query(field(flow, "url")), "state")
  let assert Ok(_) =
    oauth_flows.input_identified(
      flows,
      home,
      id,
      etag.strong(asked),
      "http://127.0.0.1:9/cb?code=cy&state=" <> state,
      [login],
    )
  assert field(settle(flows, home, id, login, soon()), "state") == "complete"
  scratch.cleanup(root)
}

/// Pastes `text` into the waiting sign-in `id` and returns its record once
/// the flow has said why it waits on.
fn paste_again(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
  flow: String,
  text: String,
) -> String {
  let assert Ok(_) =
    oauth_flows.input_identified(flows, home, id, etag.strong(flow), text, [
      login,
    ])
  reported(flows, home, id, login, field(flow, "progress"), soon())
}

/// The record of `id` once its progress is no longer `before`.
fn reported(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
  before: String,
  deadline: Int,
) -> String {
  poll.settle_by(
    deadline,
    20,
    fn() {
      let assert Ok(flow) = oauth_flows.get_identified(flows, home, id, [login])
      flow
    },
    fn(flow) { field(flow, "progress") != before },
  )
}

/// Only a sign-in started as manual takes a pasted code alone; a browser
/// sign-in asks again for the address its redirect ended on.
pub fn only_a_manual_sign_in_takes_a_pasted_code_alone_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start_as(flows, home, login, oauth_flows.Browser)
  let asked = paste_again(flows, home, id, login, flow, "cy")
  assert field(asked, "state") == "waiting"
  assert string.contains(field(asked, "progress"), "manual sign-in")
  let #(id, flow) = start_as(flows, home, login, oauth_flows.Manual)
  let assert Ok(_) =
    oauth_flows.input_identified(flows, home, id, etag.strong(flow), "cy", [
      login,
    ])
  assert field(settle(flows, home, id, login, soon()), "state") == "complete"
  scratch.cleanup(root)
}

fn device_login(waiting: process.Subject(process.Subject(Nil))) -> oauth.Login {
  oauth.Login(
    "fake-device",
    "add fake device account",
    "device code",
    oauth.Model,
    "fake-device",
    oauth.Device(fn() {
      Ok(
        #(
          "https://auth.example/device?user_code=ABCD-1234",
          "Confirm code ABCD-1234 in your browser and select Authorize.",
          fn(progress) {
            progress("Waiting for authorization…")
            let release = process.new_subject()
            process.send(waiting, release)
            let assert Ok(Nil) = process.receive(release, 10_000)
            Ok(
              dict.from_list([
                #("type", dynamic.string("oauth")),
                #("access", dynamic.string("device-access")),
                #("email", dynamic.string("device@example.com")),
              ]),
            )
          },
        ),
      )
    }),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("unused") },
    fn(credential) {
      let email =
        decode.run(credential, decode.at(["email"], decode.string))
        |> result.unwrap("")
      oauth.account(email, email, "fake device account", False)
    },
    None,
    None,
  )
}

pub fn a_device_code_flow_publishes_instructions_and_completes_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let waiting = process.new_subject()
  let login = device_login(waiting)
  let id = uuid.v7()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "fake-device",
      "fake-device",
      Some(login),
      None,
      "{\"provider\":\"fake-device\"}",
      oauth_flows.Browser,
      fn() { None },
    )
  assert field(flow, "url") == "https://auth.example/device?user_code=ABCD-1234"
  assert string.contains(field(flow, "instructions"), "ABCD-1234")
  let assert Ok(release) = process.receive(waiting, 10_000)
  process.send(release, Nil)
  let complete = settle(flows, home, id, login, soon())
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "device@example.com"
  scratch.cleanup(root)
}

/// A sign-in that ended keeps no authorization address, whose query can name
/// the resource it was for: a completed, failed or cancelled record has no
/// `url`, as clients read it and in oauth-logins.json.
pub fn an_ended_sign_in_keeps_no_authorization_address_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  let completed = sign_in(flows, home, "good", None)
  let failed = sign_in(flows, home, "bad", None)
  let #(id, _) = start(flows, home, login)
  let assert Ok(cancelled) =
    oauth_flows.cancel_identified(flows, home, id, [login])
  let url = fn(flow) {
    let assert Ok(url) =
      json.parse(flow, decode.at(["url"], decode.optional(decode.string)))
    url
  }
  assert list.map([completed, failed, cancelled], field(_, "state"))
    == ["complete", "failed", "cancelled"]
  assert list.map([completed, failed, cancelled], url) == [None, None, None]
  let assert Ok(stored) = read_file(home <> "/oauth-logins.json")
  let assert Ok(stored) = bit_array.to_string(stored)
  assert !string.contains(stored, "auth.example/authorize")
  scratch.cleanup(root)
}

/// A sign-in that could not start, as one whose callback port is taken,
/// ends with why and no progress: nothing waits for authorization.
pub fn a_sign_in_that_could_not_start_reports_no_progress_test() -> Nil {
  let taken = occupy(0)
  let #(root, _, home) = scratch.fixture()
  let #(_, failed) =
    start(
      service(),
      home,
      fake(oauth.Callback("127.0.0.1", taken.1, "/cb", [])),
    )
  assert field(failed, "state") == "failed"
  assert field(failed, "progress") == ""
  release(taken)
  scratch.cleanup(root)
}

/// A provider accepts redirects only to the ports it lists, so a busy port
/// moves to those alone, and a sign-in that finds none says which ports to
/// free. The defect: a second ChatGPT sign-in failed without naming its port.
pub fn a_busy_port_moves_only_where_the_provider_allows_test() -> Nil {
  let taken = occupy(0)
  let other = occupy(0)
  let port = taken.1
  let named = fn(ports) { string.join(list.map(ports, int.to_string), " and ") }
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let #(_, alone) =
    start(flows, home, fake(oauth.Callback("127.0.0.1", port, "/cb", [])))
  assert field(alone, "state") == "failed"
  assert string.contains(
    failure(alone).1,
    "Port " <> named([port]) <> " is in use",
  )
  let listed = fake(oauth.Callback("127.0.0.1", port, "/cb", [other.1]))
  let #(_, both) = start(flows, home, listed)
  assert field(both, "state") == "failed"
  assert string.contains(
    failure(both).1,
    "Ports " <> named([port, other.1]) <> " are in use",
  )
  release(other)
  // A sign-in on the other port completes there.
  let #(id, moved) = start(flows, home, listed)
  let pairs = query(field(moved, "url"))
  let assert Ok(redirect) = list.key_find(pairs, "redirect_uri")
  let assert Ok(state) = list.key_find(pairs, "state")
  assert string.contains(redirect, ":" <> int.to_string(other.1) <> "/cb")
  assert fetch(redirect <> "?code=cb&state=" <> state)
    == #(200, oauth_page.completed())
  assert field(settle(flows, home, id, listed, soon()), "state") == "complete"
  let #(id, any) =
    start(flows, home, fake(oauth.Callback("127.0.0.1", port, "/cb", [0])))
  let assert Ok(redirect) =
    list.key_find(query(field(any, "url")), "redirect_uri")
  assert !string.contains(redirect, ":" <> int.to_string(port) <> "/")
  let assert Ok(_) = oauth_flows.cancel_identified(flows, home, id, [listed])
  release(taken)
  scratch.cleanup(root)
}

pub fn the_browser_gets_its_page_when_the_callback_completes_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let pairs = query(field(flow, "url"))
  let assert Ok(redirect) = list.key_find(pairs, "redirect_uri")
  let assert Ok(state) = list.key_find(pairs, "state")
  let base = case string.split_once(redirect, "/cb") {
    Ok(#(base, _)) -> base
    Error(Nil) -> panic as "redirect has no callback path"
  }
  assert fetch(base <> "/elsewhere") == #(404, page("Not found."))
  // The callback ends the flow, which closes its listener; the browser
  // still gets the whole page.
  assert fetch(redirect <> "?code=cb&state=" <> state)
    == #(200, oauth_page.completed())
  let complete = settle(flows, home, id, login, soon())
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "cb@example.com"
  // The listener closed with the flow.
  assert fetch(redirect).0 == 0
  scratch.cleanup(root)
}

/// A callback with this sign-in's state from another authorization server
/// than the one its login recorded is a mix-up (RFC 9207): the sign-in ends
/// at once, telling the person why, instead of waiting out its timeout.
pub fn a_mix_up_ends_the_sign_in_and_says_so_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login =
    oauth.Login(
      ..ephemeral(),
      issuer: Some(oauth.Issuer("https://as.example", True)),
    )
  let #(id, flow) = start(flows, home, login)
  let pairs = query(field(flow, "url"))
  let assert Ok(redirect) = list.key_find(pairs, "redirect_uri")
  let assert Ok(state) = list.key_find(pairs, "state")
  let _ =
    fetch(redirect <> "?code=cb&state=" <> state <> "&iss=https://evil.example")
  let failed = settle(flows, home, id, login, soon())
  assert field(failed, "state") == "failed"
  assert failure(failed)
    == #("sign_in_failed", "The answer came from another authorization server.")
  assert auth_accounts.accounts(home, login) == []
  scratch.cleanup(root)
}

/// A callback whose state is not this attempt's is not exchanged: the flow
/// waits on, and the callback with its own state signs in.
pub fn a_callback_with_another_state_is_not_exchanged_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let pairs = query(field(flow, "url"))
  let assert Ok(redirect) = list.key_find(pairs, "redirect_uri")
  let assert Ok(state) = list.key_find(pairs, "state")
  let _ = fetch(redirect <> "?code=forged&state=not-" <> state)
  assert fetch(redirect <> "?code=cb&state=" <> state)
    == #(200, oauth_page.completed())
  let complete = settle(flows, home, id, login, soon())
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "cb@example.com"
  scratch.cleanup(root)
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn starting_and_cancelling_sign_ins_creates_no_atoms_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = ephemeral()
  // Load every module a cycle uses before counting.
  cycle(flows, home, login)
  let before = atom_count()
  list.each(list.repeat(Nil, 50), fn(_) { cycle(flows, home, login) })
  assert atom_count() == before
  scratch.cleanup(root)
}

fn cycle(flows: oauth_flows.Service, home: String, login: oauth.Login) -> Nil {
  let #(id, _) = start(flows, home, login)
  let assert Ok(cancelled) =
    oauth_flows.cancel_identified(flows, home, id, [login])
  assert field(cancelled, "state") == "cancelled"
}

fn page(text: String) -> String {
  "<!doctype html><meta charset=utf-8><title>albedo</title><p>"
  <> text
  <> "</p>"
}

type SystemInfo {
  AtomCount
}

fn atom_count() -> Int {
  system_info(AtomCount)
}

@external(erlang, "erlang", "system_info")
fn system_info(item: SystemInfo) -> Int

/// The status and body of a GET, or status 0 when no full response arrived.
fn fetch(url: String) -> #(Int, String) {
  case
    buffered.send(
      albedo_http.options(),
      "get",
      url,
      [],
      None,
      buffered.Timeouts(5000, 5000),
      follow_redirects: True,
    )
  {
    Ok(buffered.Response(status, _, body)) -> {
      let assert Ok(body) = bit_array.to_string(body)
      #(status, body)
    }
    Error(_) -> #(0, "")
  }
}

/// A sign-in service of its own for one test.
/// A new sign-in has created no accounts, so describing it reads no saved
/// profile. A `providers` section that is not an object once failed that
/// description after the flow had started and its record was saved, and the
/// running flow was left untracked: a later read reported it stopped.
pub fn a_sign_in_starts_beside_a_malformed_providers_section_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ = write_file(home <> "/config.json", "{\"providers\":\"bad\"}")
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  assert field(flow, "state") == "waiting"
  let assert Ok(read) = oauth_flows.get_identified(flows, home, id, [login])
  assert field(read, "state") == "waiting"
  let assert Ok(cancelled) =
    oauth_flows.cancel_identified(flows, home, id, [login])
  assert field(cancelled, "state") != "waiting"
  scratch.cleanup(root)
}

/// A sign-in whose credential its owner keeps, as MCP keeps a server's
/// tokens, records the store key as its account id. With no saved accounts it
/// created none, so a malformed providers section cannot fail its polling.
pub fn a_kept_sign_in_completes_beside_a_malformed_providers_section_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ = write_file(home <> "/config.json", "{\"providers\":\"bad\"}")
  let flows = service()
  let login = ephemeral()
  let id = uuid.v7()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "fake",
      "fake",
      Some(login),
      Some(fn(creds, _credential) { Ok(creds) }),
      "{\"provider\":\"fake\"}",
      oauth_flows.Browser,
      fn() { None },
    )
  let assert Ok(state) = list.key_find(query(field(flow, "url")), "state")
  let assert Ok(_) =
    oauth_flows.input_identified(
      flows,
      home,
      id,
      etag.strong(flow),
      "http://127.0.0.1:9/cb?code=kept&state=" <> state,
      [login],
    )
  let complete = settle(flows, home, id, login, soon())
  assert field(complete, "state") == "complete"
  assert account_ids(complete) == []
  let assert Ok(read) = oauth_flows.get_identified(flows, home, id, [login])
  assert read == complete
  scratch.cleanup(root)
}

/// A sign-in authorizes and exchanges on its service's network route: an
/// editor's MCP server takes the MCP route, as a configured one does, not
/// one named for its URL.
pub fn an_mcp_sign_in_takes_the_mcp_route_test() -> Nil {
  assert oauth_flows.service("mcp:docs") == network.Mcp
  assert oauth_flows.service(
      editor_mcp.sign_in_prefix <> "https://mcp.example/mcp?key=query",
    )
    == network.Mcp
  assert oauth_flows.service("openai") == network.Extension("openai")
}

/// An editor server's sign-in names it by origin to clients and the log,
/// and keeps the exact provider private: its URL's path and query may hold
/// secrets. A provider shown as itself is shown whole.
pub fn a_sign_in_shows_clients_and_the_log_only_its_shown_provider_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let provider = "mcp-editor:https://mcp.example/private/path?key=query-secret"
  let shown = "mcp-editor:https://mcp.example"
  let login =
    oauth.Login(
      ..ephemeral(),
      provider:,
      issuer: Some(oauth.Issuer("https://as.example", True)),
    )
  let log = root <> "/warnings.log"
  let handler = add_log_handler(log)
  let id = uuid.v7()
  use <- logging(handler, root)
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      provider,
      shown,
      Some(login),
      None,
      "{}",
      oauth_flows.Browser,
      fn() { None },
    )
  let assert Ok(read) = oauth_flows.get_identified(flows, home, id, [])
  // An answer from another authorization server ends the sign-in.
  let pairs = query(field(flow, "url"))
  let assert Ok(redirect) = list.key_find(pairs, "redirect_uri")
  let assert Ok(state) = list.key_find(pairs, "state")
  let _ =
    fetch(redirect <> "?code=cb&state=" <> state <> "&iss=https://evil.example")
  let failed = settle(flows, home, id, login, soon())
  assert field(failed, "state") == "failed"
  let logged = flushed(handler, log)
  assert string.contains(logged, id <> " (" <> shown <> ") failed")
  list.each([flow, read, failed, logged], fn(text) {
    assert !string.contains(text, "private/path")
    assert !string.contains(text, "query-secret")
  })
  assert field(flow, "provider") == shown
  assert field(read, "provider") == shown

  let #(_, plain) = start(flows, home, ephemeral())
  assert field(plain, "provider") == "fake"
}

/// Sends warnings to the file `path` through a handler of this call's own,
/// and returns its id.
fn add_log_handler(path: String) -> atom.Atom {
  let handler = atom.create("oauth_test_warnings_" <> ids.random_hex(8))
  let config =
    dynamic.properties([
      #(
        key("config"),
        dynamic.properties([
          #(key("file"), charlist(path)),
        ]),
      ),
      #(key("level"), key("warning")),
    ])
  assert add_handler(handler, config, 3) == key("ok")
  handler
}

/// OTP refuses the handler when its file process takes over 5 seconds to
/// start, which happens on a busy CI runner, so this tries up to `tries` times.
fn add_handler(
  handler: atom.Atom,
  config: dynamic.Dynamic,
  tries: Int,
) -> dynamic.Dynamic {
  let answer = logger_add_handler(handler, atom.create("logger_std_h"), config)
  case answer == key("ok") || tries <= 1 {
    True -> answer
    False -> add_handler(handler, config, tries - 1)
  }
}

fn key(name: String) -> dynamic.Dynamic {
  atom.to_dynamic(atom.create(name))
}

/// Runs `body`, then removes `handler` and the scratch `root`, whether or not
/// it passed: a logger handler outlives the test otherwise.
fn logging(handler: atom.Atom, root: String, body: fn() -> Nil) -> Nil {
  albedo_protect.finally(body, fn() {
    remove_log_handler(handler)
    scratch.cleanup(root)
  })
}

fn remove_log_handler(handler: atom.Atom) -> Nil {
  let _ = logger_remove_handler(handler)
  Nil
}

/// What `handler` has written to `path` so far.
fn flushed(handler: atom.Atom, path: String) -> String {
  let _ = logger_std_h_filesync(handler)
  let assert Ok(bytes) = read_file(path)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

@external(erlang, "logger", "add_handler")
fn logger_add_handler(
  id: atom.Atom,
  module: atom.Atom,
  config: dynamic.Dynamic,
) -> dynamic.Dynamic

@external(erlang, "logger", "remove_handler")
fn logger_remove_handler(id: atom.Atom) -> dynamic.Dynamic

@external(erlang, "logger_std_h", "filesync")
fn logger_std_h_filesync(id: atom.Atom) -> dynamic.Dynamic

@external(erlang, "unicode", "characters_to_list")
fn charlist(text: String) -> dynamic.Dynamic

fn service() -> oauth_flows.Service {
  let assert Ok(service) = oauth_flows.start()
  service
}

/// A loopback listener on `port`, and the port it bound.
fn occupy(port: Int) -> #(Socket, Int) {
  let assert Ok(socket) = tcp_listen(port, [Ip(#(127, 0, 0, 1))])
  let assert Ok(#(_, bound)) = sockname(socket)
  #(socket, bound)
}

fn release(taken: #(Socket, Int)) -> Nil {
  tcp_close(taken.0)
  Nil
}

type Socket

type ListenOption {
  Ip(#(Int, Int, Int, Int))
}

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(
  port: Int,
  options: List(ListenOption),
) -> Result(Socket, dynamic.Dynamic)

@external(erlang, "inet", "sockname")
fn sockname(
  socket: Socket,
) -> Result(#(#(Int, Int, Int, Int), Int), dynamic.Dynamic)

@external(erlang, "gen_tcp", "close")
fn tcp_close(socket: Socket) -> dynamic.Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, dynamic.Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, content: String) -> dynamic.Dynamic
