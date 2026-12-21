//// Browser OAuth sign-ins that the daemon runs for every client. An extension
//// describes its provider here. The sign-in service in `oauth_flows` owns the
//// callback listener, the race with a pasted code, and sign-in commits.
//// `auth_accounts` owns account storage and public descriptors.

import albedo_clock
import albedo_http/buffered
import albedo_oauth/device
import albedo_sdk/accounts
import albedo_sdk/http
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Selector}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import gleam/uri

pub type LoginKind {
  Model
  /// Look up the first profile with the credential just exchanged, before
  /// the sign-in commits it to the supplied home.
  ModelWithCatalog(
    first_profile: fn(String, Dynamic) -> Option(#(String, String)),
  )
  Service
}

pub type Login {
  Login(
    /// The profile extension this sign-in serves, e.g. "codex".
    provider: String,
    /// Display name of the service, such as "Mistral". Clients supply the sign-in action.
    label: String,
    detail: String,
    kind: LoginKind,
    /// The creds.json accounts key holding one account object or an array of them.
    store: String,
    callback: Callback,
    /// The authorize url for a grant, or why this sign-in cannot start.
    authorize: fn(Grant) -> Result(String, String),
    /// Trades the code for the credential object to store. `progress`
    /// reports slow follow-up steps such as account provisioning.
    exchange: fn(Grant, String, fn(String) -> Nil) ->
      Result(Dict(String, Dynamic), String),
    /// Names a stored credential. Equal ids are the same account.
    account: fn(Dynamic) -> Account,
    /// What clients show before this sign-in and before the first message on
    /// it, when the provider forbids its use outside its own apps.
    terms: Option(Terms),
    /// The authorization server a callback sign-in's responses must come
    /// from, when its validated metadata names one (RFC 9207).
    issuer: Option(Issuer),
  )
}

/// An authorization server's issuer, as its metadata names it, and whether
/// the metadata says each authorization response carries it in `iss`
/// (`authorization_response_iss_parameter_supported`).
pub type Issuer {
  Issuer(id: String, promised: Bool)
}

/// A sign-in a resolver names at request time, and `shown`, the provider its
/// sign-in record shows clients and logs: the provider itself unless that
/// holds a secret, such as an editor server's full URL.
pub type Resolved {
  Resolved(login: Login, shown: String)
}

/// Puts a completed sign-in's credential into creds.json: given the current
/// document and the credential, the next document, or an error. It runs under
/// the settings lock, so it must be pure. A sign-in without one is stored as
/// a provider account under its login's `store` key.
pub type Keep =
  fn(Dynamic, Dynamic) -> Result(Dynamic, String)

/// A provider's terms warning. `about` names the account it concerns, and
/// clients record its dismissal under the notice id `terms:<provider>`.
pub type Terms {
  Terms(about: String, headline: String, paragraphs: List(String))
}

/// with `fixed`, a busy port fails instead of falling back to an ephemeral one.
pub type Callback {
  Callback(host: String, port: Int, path: String, fixed: Bool)
  Device(
    start: fn() ->
      Result(
        #(
          String,
          String,
          fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
        ),
        String,
      ),
  )
  /// no loopback listener opens. the redirect is `urn:ietf:wg:oauth:2.0:oob`.
  Paste
}

/// An RFC 8628 device authorization that the daemon runs: ask `server` for a
/// code at `code_path`, show it, and poll `token_path` until the person
/// approves. Every request is a POST carrying `headers`.
///
/// Build it inside the `device` callback, not when the extension is declared:
/// a sealed build caches declarations, so a server or header read from the
/// environment at declaration time would be frozen into the build.
pub type DeviceFlow {
  DeviceFlow(
    /// Base url of the authorization server; a trailing `/` is dropped.
    server: String,
    code_path: String,
    token_path: String,
    /// The extra fields of the code request and of each poll, and how the
    /// server expects them encoded. Each poll also carries `device_code`.
    payload: DevicePayload,
    headers: List(#(String, String)),
    /// What a sign-in waiting for approval reports.
    progress: String,
    /// The text shown with the code, given the user code and the
    /// verification url.
    instructions: fn(String, String) -> String,
    /// Builds the credential to store from the decoded token response, or
    /// says why the sign-in cannot complete. Called once, after approval.
    credential: fn(Dict(String, Dynamic)) ->
      Result(Dict(String, Dynamic), String),
  )
}

/// Request bodies of a device flow. JSON fields are written in name order.
pub type DevicePayload {
  Form(code: List(#(String, String)), token: List(#(String, String)))
  Json(code: List(#(String, json.Json)), token: List(#(String, json.Json)))
}

/// The sign-in flows `login` offers: a device login only its own, called
/// "browser"; a paste login only the manual one, and none when it names its
/// authorization server, since the code pasted into its client carries no
/// `iss` to check (RFC 9207); any other the browser flow, and a manual one
/// unless it names its authorization server.
pub fn flows(login: Login) -> List(String) {
  case login.callback, login.issuer {
    Paste, option.None -> ["manual"]
    Paste, option.Some(_) -> []
    Device(_), _ -> ["browser"]
    _, option.Some(_) -> ["browser"]
    _, option.None -> ["browser", "manual"]
  }
}

/// A `Device` callback that builds its flow each time a sign-in starts.
pub fn device(flow: fn() -> DeviceFlow) -> Callback {
  Device(fn() { device_start(flow()) })
}

/// Asks for a device code. On success returns the verification url, the
/// instructions, and the function that polls until approval, reporting
/// progress through its argument.
fn device_start(
  flow: DeviceFlow,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  let #(code_body, token_body) = case flow.payload {
    Form(code:, token:) -> #(#(form_type, form_encode(code)), fn(device_code) {
      #(form_type, form_encode([#("device_code", device_code), ..token]))
    })
    Json(code:, token:) -> #(#(json_type, json_encode(code)), fn(device_code) {
      #(
        json_type,
        json_encode([#("device_code", json.string(device_code)), ..token]),
      )
    })
  }
  let device =
    device.Flow(
      server: flow.server,
      code_path: flow.code_path,
      token_path: flow.token_path,
      code_body:,
      token_body:,
      headers: flow.headers,
      send: device_send,
    )
  use authorization <- result.try(
    device.authorize(device) |> result.map_error(device_failure),
  )
  let url = authorization.verification_url
  let complete = fn(progress) {
    // A poll waits for its interval, unscaled, or until the sign-in hands
    // the polling process input.
    let wait = fn(interval) {
      progress(flow.progress)
      process.new_selector()
      |> select_input(fn(_) { Nil })
      |> process.selector_receive(interval)
      |> result.unwrap(Nil)
    }
    case device.await_token(device, authorization, wait) {
      Ok(token) -> flow.credential(token)
      Error(failure) -> Error(device_failure(failure))
    }
  }
  Ok(#(url, flow.instructions(authorization.user_code, url), complete))
}

/// A device flow's request, sent through the SDK's HTTP client so the
/// calling process's network route applies.
fn device_send(
  sent: request.Request(BitArray),
) -> Result(response.Response(BitArray), Nil) {
  let content_type =
    request.get_header(sent, "content-type") |> result.unwrap("")
  let headers =
    list.filter(sent.headers, fn(header) { header.0 != "content-type" })
  http.request(
    "post",
    uri.to_string(request.to_uri(sent)),
    headers,
    Some(buffered.Body(content_type, sent.body)),
    buffered.Timeouts(30_000, 10_000),
  )
  |> result.map(fn(answer) {
    response.new(answer.status) |> response.set_body(answer.body)
  })
  |> result.replace_error(Nil)
}

/// What a sign-in reports when its device flow stops.
fn device_failure(failure: device.Error) -> String {
  case failure {
    device.Unreachable(host) -> "could not reach " <> host
    device.Refused(device.CodeRequest, status, body) ->
      http.failure("Device authorization", status, body)
    device.Refused(device.TokenRequest, status, body) ->
      http.failure("Device token exchange", status, body)
    device.Incomplete(device.CodeRequest) ->
      "The device authorization response was incomplete."
    device.Incomplete(device.TokenRequest) ->
      "The device token response was incomplete."
    device.Expired -> "The device code expired; start the sign-in again."
    device.Denied -> "The authorization was denied."
    device.Failed(code) -> "The authorization failed: " <> code
  }
}

const form_type = "application/x-www-form-urlencoded"

const json_type = "application/json"

/// Encode OAuth form fields using the shared HTTP form encoder.
pub fn form_encode(fields: List(#(String, String))) -> String {
  http.form_encode(fields)
}

/// Fields as `application/x-www-form-urlencoded`, as OTP's
/// `uri_string:compose_query` writes them (`+` for spaces, `*-._` unescaped).
pub fn form_query(fields: List(#(String, String))) -> String {
  case fields {
    // `uri_string:compose_query([])` returns an empty list rather than a binary.
    [] -> ""
    _ -> compose_query(fields)
  }
}

/// One form-encoded component (`+` for spaces, `*-._` unescaped), as OAuth
/// HTTP Basic client credentials require (RFC 6749 section 2.3.1).
pub fn form_component(value: String) -> String {
  compose_query_flag([#(value, True)])
}

@external(erlang, "uri_string", "compose_query")
fn compose_query(fields: List(#(String, String))) -> String

@external(erlang, "uri_string", "compose_query")
fn compose_query_flag(fields: List(#(String, Bool))) -> String

/// A JSON object with its fields in name order; of repeated names the last
/// is kept.
pub fn json_encode(fields: List(#(String, json.Json))) -> String {
  fields
  |> list.fold(dict.new(), fn(found, field) {
    dict.insert(found, field.0, field.1)
  })
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> json.object
  |> json.to_string
}

/// One sign-in attempt: the redirect it uses, its state nonce, and the PKCE
/// pair. `exchange` receives it with `issuer` set to the `iss` the
/// authorization response carried (RFC 9207), for an exchange that checks
/// it. `authorize` always sees `None`.
pub type Grant {
  Grant(
    redirect: String,
    state: String,
    verifier: String,
    challenge: String,
    issuer: Option(String),
  )
}

/// How a sign-in describes a stored credential. `id` names the account: equal
/// ids are the same account, and it must never be the email alone, since
/// several accounts can share one. `email`, `plan` and `workspace` are what
/// the provider reported, `None` when unknown; never guess them.
/// `needs_sign_in` is a provider-specific mark that the credential cannot be
/// used until it is signed in again, such as a suspension; the shared
/// `needsSignIn` mark is read by `auth_accounts` on its own.
pub type Account {
  Account(
    id: String,
    label: String,
    detail: String,
    selected: Bool,
    email: Option(String),
    plan: Option(String),
    needs_sign_in: Bool,
    /// The organization or workspace name the provider reports for the
    /// account, which tells apart accounts sharing an email.
    workspace: Option(String),
  )
}

/// An account descriptor without an email, plan or sign-in mark.
pub fn account(
  id id: String,
  label label: String,
  detail detail: String,
  selected selected: Bool,
) -> Account {
  Account(
    id,
    label,
    detail,
    selected,
    option.None,
    option.None,
    False,
    option.None,
  )
}

/// A subscription tier as `/auth` shows it, its first letter in upper case:
/// `plus` reads `Plus`. `None` for empty text.
pub fn plan(tier: String) -> Option(String) {
  case string.pop_grapheme(string.trim(tier)) {
    Ok(#(first, rest)) -> option.Some(string.uppercase(first) <> rest)
    Error(_) -> option.None
  }
}

/// A nonempty string field of a stored credential, `None` otherwise.
pub fn reported(credential: Dynamic, field: String) -> Option(String) {
  case decode.run(credential, decode.at([field], decode.string)) {
    Ok(value) ->
      case string.trim(value) {
        "" -> option.None
        trimmed -> option.Some(trimmed)
      }
    Error(_) -> option.None
  }
}

/// Whether the user selected a stored credential: `"selected": true`.
pub fn selected(credential: Dynamic) -> Bool {
  decode.run(credential, decode.at(["selected"], decode.bool)) == Ok(True)
}

/// "limited until <time>" while a stored credential is inside a recorded
/// limit, read from its `limitedUntil`; empty otherwise. A credential limited
/// only per meter has no single time to show, so it shows nothing.
pub fn limit_detail(credential: Dynamic, now_ms: Int) -> String {
  case
    limited(credential, now_ms),
    decode.run(credential, decode.at(["limitedUntil"], decode.int))
  {
    True, Ok(until) -> "limited until " <> local_time(until)
    _, _ -> ""
  }
}

/// Whether a stored credential map is inside a recorded rate limit at
/// `now_ms`, by its legacy `limitedUntil` or any per-meter mark.
fn limited(credential: Dynamic, now_ms: Int) -> Bool {
  accounts.limited(credential, now_ms)
}

/// A limit's end as /login shows it: `HH:MM` today, else with the date.
pub fn local_time(ms: Int) -> String {
  accounts.local_time(ms)
}

/// Append a question mark and URL-encoded query fields to `base`.
/// Pass a base URL without an existing query string.
pub fn authorize_url(base: String, query: List(#(String, String))) -> String {
  base <> "?" <> uri.query_to_string(query)
}

/// Wait in a `Device` completion worker until the interval elapses or one
/// submitted input arrives. The input is consumed only as a wake signal.
/// Uses the shared test timer scale. Cancellation remains owned by the
/// sign-in service in `oauth_flows`, which terminates the worker, including
/// during this wait or HTTP calls.
pub fn wait_for_input(milliseconds: Int) -> Nil {
  process.new_selector()
  |> select_input(fn(_) { Nil })
  |> process.selector_receive(albedo_clock.delay_ms(milliseconds))
  |> result.unwrap(Nil)
}

/// Deliver submitted input to a sign-in's flow process. It goes to the
/// process rather than to a subject, so a `Device` completion worker running
/// there wakes on input without being handed anything.
@internal
pub fn send_input(flow: Pid, text: String) -> Nil {
  send(flow, #(input_tag(), text))
  Nil
}

/// Receive input that `send_input` delivered to the calling process.
@internal
pub fn select_input(
  selector: Selector(a),
  mapping: fn(String) -> a,
) -> Selector(a) {
  process.select_record(selector, input_tag(), 1, fn(message) {
    decode.run(message, decode.at([1], decode.string))
    |> result.unwrap("")
    |> mapping
  })
}

fn input_tag() -> atom.Atom {
  atom.create("input")
}

@external(erlang, "erlang", "send")
fn send(to: Pid, message: #(atom.Atom, String)) -> #(atom.Atom, String)
