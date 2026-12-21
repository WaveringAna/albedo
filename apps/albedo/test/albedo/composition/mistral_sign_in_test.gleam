//// Mistral URL and PKCE invariants, plus scripted protocol transitions.
//// Queued input wakes make failure sequences deterministic without timer races.

import albedo/support/http_request
import albedo/support/scratch
import albedo/support/tcp
import albedo/support/uuid
import albedo_clock
import albedo_ext_mistral/sign_in
import albedo_protect
import albedo_sdk/auth_accounts
import albedo_sdk/oauth
import albedo_sdk/oauth_flows
import gleam/bit_array
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}

const console = "https://console.mistral.ai"

const api = "https://console.mistral.ai/api"

pub fn returned_urls_must_stay_under_the_console_test() -> Nil {
  let cases = [
    #("https://console.mistral.ai/vibe/x", console, True),
    #("https://console.mistral.ai", console, True),
    #("https://console.mistral.ai/", console, True),
    #("https://console.mistral.ai/api/vibe/poll/1", api, True),
    #("https://console.mistral.ai/api", api, True),
    #("https://console.mistral.ai/api2/poll", api, False),
    #("https://console.mistral.ai/apix", api, False),
    #("https://console.mistral.ai/other", api, False),
    #("http://console.mistral.ai/api/p", api, False),
    #("HTTPS://console.mistral.ai/api/p", api, False),
    #("https://CONSOLE.mistral.ai/api/p", api, False),
    #("https://console.mistral.ai:443/api/p", api, False),
    #("https://evil.test/api/p", api, False),
    #("https://console.mistral.ai.evil.test/api/p", api, False),
    #("https://user@console.mistral.ai/api/p", api, True),
    #("https://console.mistral.ai/api/p?x=1#f", api, True),
    #("/api/p", api, False),
    #("not a url", api, False),
    #("http://127.0.0.1:8080/api/vibe/p", "http://127.0.0.1:8080/api", True),
    #("http://127.0.0.1:8081/api/vibe/p", "http://127.0.0.1:8080/api", False),
    #("http://127.0.0.1/api/vibe/p", "http://127.0.0.1:8080/api", False),
    #("https://console.mistral.ai/api/../x", api, True),
    #("https://console.mistral.ai/api/%2e%2e/x", api, True),
  ]
  assert list.filter(cases, fn(case_) {
      sign_in.under(case_.0, case_.1) != case_.2
    })
    == []
}

pub fn pkce_uses_unpadded_url_safe_base64_test() -> Nil {
  assert sign_in.verifier(<<0, 1, 2, 250, 251, 252, 253, 254, 255>>)
    == "AAEC-vv8_f7_"
  assert sign_in.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
  assert sign_in.verifier(<<0:size(512)>>) |> string_length == 86
}

pub fn a_minted_key_is_stored_as_a_labelled_key_account_test() -> Nil {
  assert sign_in.credential("sk-mistral-123456")
    == dict.from_list([
      #("type", dynamic.string("key")),
      #("apiKey", dynamic.string("sk-mistral-123456")),
      #("endpoint", dynamic.string("")),
      #("label", dynamic.string("Mistral sign-in b520d414")),
    ])
}

@external(erlang, "erlang", "byte_size")
fn string_length(text: String) -> Int

/// A loopback stand-in for Mistral's console: answers the sign-in start
/// with fixed urls, the status poll from a script, and the exchange with a
/// key, recording every request it was sent.
type Server {
  Server(queries: Subject(Subject(List(Request))))
}

/// A request's method, path and body.
type Request =
  #(String, String, String)

type Console {
  Console(base: String, poll_origin: String, expires_at: String)
}

/// Runs `body` with a console's base url. `expires_at` is the start
/// response's `expires_at`. `origin` replaces the console origin in the
/// returned poll url when it is not empty. `polls` are `#(status, body)`
/// answered in order, then pending. The console ends, and inputs left
/// queued are dropped, however `body` ends.
fn with_server(
  expires_at: String,
  polls: List(#(Int, String)),
  origin: String,
  body: fn(String, Server) -> a,
) -> a {
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Ip(tcp.loopback),
      tcp.Active(False),
      tcp.Reuseaddr(True),
      tcp.Packet(tcp.HttpBin),
    ])
  let base = "http://127.0.0.1:" <> int.to_string(tcp.port(listener))
  let console =
    Console(
      base,
      case origin {
        "" -> base
        other -> other
      },
      expires_at,
    )
  let ready = process.new_subject()
  let server =
    process.spawn_unlinked(fn() {
      let queries = process.new_subject()
      process.send(ready, queries)
      serve(listener, console, polls, [], queries)
    })
  let monitor = process.monitor(server)
  use <- albedo_protect.finally(after: fn() {
    process.kill(server)
    let _ =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { Nil })
      |> process.selector_receive_forever
    tcp.close(listener)
    flush_inputs()
  })
  let assert Ok(queries) = process.receive(ready, 10_000)
  body(base, Server(queries))
}

fn serve(
  listener: tcp.Socket,
  console: Console,
  polls: List(#(Int, String)),
  seen: List(Request),
  queries: Subject(Subject(List(Request))),
) -> Nil {
  case process.receive(queries, 0) {
    Ok(reply) -> {
      process.send(reply, list.reverse(seen))
      serve(listener, console, polls, seen, queries)
    }
    Error(Nil) ->
      case tcp.accept_within(listener, 100) {
        Ok(socket) -> {
          let assert Ok(request) = http_request.read(socket, 10_000)
          let #(status, reply, rest) =
            answer(request.method, request.path, console, polls)
          let _ =
            tcp.send(
              socket,
              http_request.response(
                status,
                [#("content-type", "application/json")],
                bit_array.from_string(reply),
              ),
            )
          tcp.close(socket)
          let seen = [
            #(request.method, request.path, http_request.text(request)),
            ..seen
          ]
          serve(listener, console, rest, seen, queries)
        }
        Error(_) -> serve(listener, console, polls, seen, queries)
      }
  }
}

fn answer(
  method: String,
  path: String,
  console: Console,
  polls: List(#(Int, String)),
) -> #(Int, String, List(#(Int, String))) {
  case method, path, polls {
    "POST", "/api/vibe/sign-in", _ -> {
      let started =
        json.object([
          #("process_id", json.string("p1")),
          #("sign_in_url", json.string(console.base <> "/vibe/x")),
          #("poll_url", json.string(console.poll_origin <> "/api/vibe/poll/p1")),
          #("expires_at", json.string(console.expires_at)),
        ])
      #(200, json.to_string(started), polls)
    }
    "GET", "/api/vibe/poll/p1", [#(status, body), ..rest] -> #(
      status,
      body,
      rest,
    )
    "GET", "/api/vibe/poll/p1", [] -> #(200, "{\"status\":\"pending\"}", [])
    "POST", "/api/vibe/sign-in/p1/exchange", _ -> #(
      200,
      "{\"api_key\":\"sk-mistral-123456\"}",
      polls,
    )
    _, _, _ -> #(404, "{}", polls)
  }
}

/// The requests `server` has answered, oldest first.
fn requests(server: Server) -> List(Request) {
  let reply = process.new_subject()
  process.send(server.queries, reply)
  let assert Ok(seen) = process.receive(reply, 10_000)
  seen
}

/// Queues `count` empty inputs for the calling process's sign-in.
fn queue_inputs(count: Int) -> Nil {
  list.each(list.repeat(Nil, count), fn(_) {
    oauth.send_input(process.self(), "")
  })
}

fn flush_inputs() -> Nil {
  case
    process.new_selector()
    |> oauth.select_input(fn(_) { Nil })
    |> process.selector_receive(0)
  {
    Ok(Nil) -> flush_inputs()
    Error(Nil) -> Nil
  }
}

/// An RFC 3339 time `seconds` from now.
fn expires_in(seconds: Int) -> String {
  albedo_clock.utc_iso(albedo_clock.system_ms() + seconds * 1000)
}

const failure = #(500, "{\"error\":\"busy\"}")

const pending = #(200, "{\"status\":\"pending\"}")

const completed = #(200, "{\"status\":\"completed\",\"exchange_token\":\"tok\"}")

/// Runs a sign-in against a fake console. Each queued input ends one poll
/// wait at once, as a person's input to the sign-in would.
fn run(
  expires_at: String,
  polls: List(#(Int, String)),
  poll_origin: String,
  inputs: Int,
) -> #(Result(dict.Dict(String, dynamic.Dynamic), String), List(Request)) {
  use base, server <- with_server(expires_at, polls, poll_origin)
  let outcome = case sign_in.device_start_at(base <> "/") {
    Ok(#(url, _, complete)) -> {
      assert url == base <> "/vibe/x"
      queue_inputs(inputs)
      complete(fn(_) { Nil })
    }
    Error(reason) -> Error(reason)
  }
  let seen = requests(server)
  #(outcome, seen)
}

pub fn a_pending_answer_resets_the_failure_count_test() -> Nil {
  let #(outcome, seen) =
    run(
      expires_in(600),
      [failure, failure, pending, failure, failure, completed],
      "",
      6,
    )
  assert outcome == Ok(sign_in.credential("sk-mistral-123456"))
  let assert [#("POST", "/api/vibe/sign-in", start), ..rest] = seen
  let assert [#("POST", "/api/vibe/sign-in/p1/exchange", exchange)] =
    list.filter(rest, fn(request) { request.0 == "POST" })
  assert list.length(rest) == 7
  // The exchange proves the verifier behind the challenge sent at the start.
  let assert Ok(challenge) =
    json.parse(start, {
      use challenge <- decode.field("code_challenge", decode.string)
      use method <- decode.field("code_challenge_method", decode.string)
      assert method == "S256"
      decode.success(challenge)
    })
  let assert Ok(verifier) =
    json.parse(exchange, {
      use token <- decode.field("exchange_token", decode.string)
      use verifier <- decode.field("code_verifier", decode.string)
      assert token == "tok"
      decode.success(verifier)
    })
  assert sign_in.challenge(verifier) == challenge
}

pub fn three_failures_in_a_row_end_the_sign_in_test() -> Nil {
  let #(outcome, seen) =
    run(expires_in(600), [failure, failure, failure, completed], "", 3)
  assert outcome
    == Error("Mistral sign-in status failed (500): {\"error\":\"busy\"}")
  assert list.length(seen) == 4
}

pub fn a_poll_url_off_the_console_is_refused_test() -> Nil {
  let #(outcome, seen) = run(expires_in(600), [], "http://127.0.0.2:1", 0)
  assert outcome == Error("Mistral sign-in returned an unexpected URL.")
  assert list.length(seen) == 1
}

// Boundary arithmetic is deterministic here; scheduler timing cannot test it.
pub fn console_expiry_uses_a_monotonic_duration_test() -> Nil {
  assert sign_in.expiry_deadline("2026-01-01T00:00:01Z", 1_767_225_600_000, 123)
    == 1123
  assert sign_in.expiry_deadline("bad", 1_767_225_600_000, 123) == 600_123
  assert sign_in.expiry_deadline("2026-01-01T00:00:00Z", 1_767_225_600_000, 123)
    == 600_123
}

pub fn terminal_and_malformed_statuses_never_exchange_test() -> Nil {
  let cases = [
    #(410, "{}", "Mistral sign-in expired."),
    #(200, "{\"status\":\"expired\"}", "Mistral sign-in expired."),
    #(200, "{\"status\":\"denied\"}", "Mistral sign-in was denied."),
    #(
      200,
      "{\"status\":\"error\",\"message\":\"refused\"}",
      "Mistral sign-in failed: refused",
    ),
    #(200, "{\"status\":\"error\",\"message\":42}", "Mistral sign-in failed."),
    #(
      200,
      "{\"status\":\"completed\",\"exchange_token\":\"\"}",
      "Mistral sign-in returned an unknown state.",
    ),
    #(200, "not json", "Mistral sign-in returned an unknown state."),
  ]
  list.each(cases, fn(case_) {
    let #(outcome, seen) = run(expires_in(600), [#(case_.0, case_.1)], "", 1)
    assert outcome == Error(case_.2)
    assert list.length(seen) == 2
  })
}

// Cancellation must terminate the real OAuth completion worker before
// polling. The test synchronizes at the worker's progress callback, then
// cancels through the actual OAuth owner; monitoring proves the worker's
// death without a sleep.
pub fn cancellation_stops_the_poll_worker_without_saving_a_key_test() -> Nil {
  use base, server <- with_server(expires_in(600), [], "")
  let #(root, _, home) = scratch.fixture()
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(root) })
  let waiting = process.new_subject()
  let start = fn() {
    let assert Ok(#(url, instructions, complete)) =
      sign_in.device_start_at(base)
    Ok(
      #(url, instructions, fn(progress) {
        complete(fn(text) {
          process.send(waiting, process.self())
          progress(text)
        })
      }),
    )
  }
  let login =
    oauth.Login(
      "mistral",
      "Mistral",
      "",
      oauth.Model,
      "mistral",
      oauth.Device(start),
      fn(_) { Error("unused") },
      fn(_, _, _) { Error("unused") },
      fn(_) {
        oauth.Account("key", "key", "", False, None, None, False, None, None)
      },
      None,
      None,
    )
  let id = uuid.v7()
  let assert Ok(flows) = oauth_flows.start()
  let assert Ok(_) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "mistral",
      "mistral",
      Some(login),
      None,
      "{}",
      oauth_flows.Browser,
      fn() { None },
    )
  let assert Ok(worker) = process.receive(waiting, 10_000)
    as "the worker never waited for a poll"
  let monitor = process.monitor(worker)
  let assert Ok(cancelled) =
    oauth_flows.cancel_identified(flows, home, id, [login])
  assert json.parse(cancelled, decode.at(["state"], decode.string))
    == Ok("cancelled")
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
    as "the worker survived the cancel"
  assert auth_accounts.accounts(home, login) == []
  let assert [#("POST", "/api/vibe/sign-in", _)] = requests(server)
  Nil
}
