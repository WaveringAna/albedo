//// A profile of the Anthropic API extension with `uploadImages` sends each
//// picture to the gateway's Files API once, then by the file id it
//// answered, as albedo's proxy serves it. The defects: a picture sent inline
//// after its upload, uploaded again on the next request, or uploaded to a
//// gateway that did not ask for it.

import albedo/support/http_request
import albedo/support/scratch
import albedo/support/tcp
import albedo_bytes
import albedo_ext_anthropic_api/wire
import albedo_ext_proxy/responses
import albedo_model as types
import albedo_openai
import albedo_protect
import albedo_sdk/anthropic_files as files
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// A whole 2x3 PNG.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

const stream =
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"m\",\"stop_reason\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

pub fn uploaded_pictures_go_by_file_id_test() -> Nil {
  let home = scratch.directory("anthropic-api-files-")
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let base = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let seen = process.new_subject()
  let server = process.spawn_unlinked(fn() { serve(listener, seen) })
  use <- albedo_protect.finally(after: fn() {
    let _ = tcp.close(listener)
    process.kill(server)
    scratch.cleanup(home)
  })
  let client = albedo_openai.client(types.ChatCompletions, base, "proxy-key")
  let store = Some(files.Store(home, "anthropic-api"))
  let assert Ok(image) = types.image("image/png", png, 2, 3, 67)
  let request =
    types.Request(
      "claude/claude-opus-5-5",
      None,
      [types.UserImage("look", [image])],
      [],
      Some(64),
      types.defaults,
    )
  let assert Ok(_) =
    wire.stream(store, client, request, [], None, fn(_) { types.Continue })
  let assert Ok(#("/v1/files", upload)) = process.receive(seen, 10_000)
  assert string.contains(upload, "filename=\"image.png\"")
  let assert Ok(#("/v1/messages", first)) = process.receive(seen, 10_000)
  assert string.contains(first, "\"file_id\":\"file_gw\"")
  assert !string.contains(first, png)
  // The next request reuses the upload.
  let assert Ok(_) =
    wire.stream(store, client, request, [], None, fn(_) { types.Continue })
  let assert Ok(#("/v1/messages", second)) = process.receive(seen, 10_000)
  assert string.contains(second, "\"file_id\":\"file_gw\"")
  // Without the setting the picture goes inline and nothing is uploaded.
  let assert Ok(_) =
    wire.stream(None, client, request, [], None, fn(_) { types.Continue })
  let assert Ok(#("/v1/messages", inline)) = process.receive(seen, 10_000)
  assert string.contains(inline, png)
  Nil
}

pub fn a_lost_thread_replays_the_full_request_without_leaking_failure_events_test() -> Nil {
  let refusal =
    "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"no thread\",\"details\":{\"error_code\":\"thread_not_found\"}}}"
  check_thread_replay(404, refusal)
}

pub fn a_mismatched_thread_fingerprint_replays_the_full_request_test() -> Nil {
  let refusal =
    "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"thinking differs\",\"details\":{\"error_code\":\"thread_fingerprint_mismatch\"}}}"
  check_thread_replay(400, refusal)
}

fn check_thread_replay(status: Int, refusal: String) -> Nil {
  use client, seen <- with_thread_server([
    #(status, "application/json", refusal),
    #(200, "text/event-stream", stream),
  ])
  let events = process.new_subject()
  let request = thread_request()
  let assert Ok(turn) =
    wire.stream(None, client, request, [], None, fn(event) {
      process.send(events, event)
      types.Continue
    })
  assert turn.response_id == Some("msg_1")
  assert turn.thread == Some("msg_1")
  let assert Ok(types.Responded(200)) = process.receive(events, 0)
  let assert Ok(types.Metered(..)) = process.receive(events, 0)
  let assert Ok(types.Served(Some("m"), None)) = process.receive(events, 0)
  let assert Ok(types.Started("msg_1")) = process.receive(events, 0)
  let assert Ok(delta) = process.receive(seen, 0)
  let assert Ok(full) = process.receive(seen, 0)
  assert process.receive(seen, 0) == Error(Nil)
  let beta = "message-threads-2026-08-12"
  assert dict.get(delta.headers, "anthropic-beta") == Ok(beta)
  assert dict.get(full.headers, "anthropic-beta") == Ok(beta)
  let delta = http_request.text(delta)
  let full = http_request.text(full)
  assert string.contains(
    delta,
    "\"thread\":{\"type\":\"continue\",\"previous_message_id\":\"msg_previous\"}",
  )
  assert string.contains(
    delta,
    "\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"new one\"},{\"type\":\"text\",\"text\":\"new two\"}]}]",
  )
  assert !string.contains(delta, "\"system\":")
  assert !string.contains(delta, "\"tools\":")
  assert string.contains(full, "\"thread\":{\"type\":\"create\"}")
  assert string.contains(full, "\"text\":\"old user\"")
  assert string.contains(full, "\"text\":\"old assistant\"")
  assert string.contains(full, "\"text\":\"latest assistant\"")
  assert string.contains(full, "\"text\":\"new two\"")
  assert string.contains(full, "\"system\":")
  assert string.contains(full, "\"tools\":")
  let name = decode.at(["tool_choice", "name"], decode.string)
  assert json.parse(delta, name) == Ok("lookup")
  assert json.parse(full, name) == Ok("lookup")
}

const unsupported_thread =
  "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"threads unavailable\",\"details\":{\"error_code\":\"thread_unsupported_request\"}}}"

pub fn an_unsupported_create_replays_without_a_thread_test() -> Nil {
  check_unthreaded_replay(types.StartThread, [])
}

pub fn a_lost_thread_then_unsupported_create_replays_without_a_thread_test() -> Nil {
  check_unthreaded_replay(types.ContinueThread("msg_previous"), [
    #(
      404,
      "application/json",
      "{\"error\":{\"details\":{\"error_code\":\"thread_not_found\"}}}",
    ),
  ])
}

fn check_unthreaded_replay(
  mode: types.Thread,
  earlier: List(#(Int, String, String)),
) -> Nil {
  use client, seen <- with_thread_server(
    list.append(earlier, [
      #(400, "application/json", unsupported_thread),
      #(200, "text/event-stream", stream),
      #(200, "text/event-stream", stream),
    ]),
  )
  let events = process.new_subject()
  let request = thread_request()
  let options = types.Options(..request.options, thread: Some(mode))
  let assert Ok(turn) =
    wire.stream(
      None,
      client,
      types.Request(..request, options:),
      [],
      None,
      fn(event) {
        process.send(events, event)
        types.Continue
      },
    )
  // The plain reply still has an id, but no thread holds it.
  assert turn.response_id == Some("msg_1")
  assert turn.thread == None
  let assert Ok(types.Responded(200)) = process.receive(events, 0)
  let assert Ok(types.Metered(..)) = process.receive(events, 0)
  let assert Ok(types.Served(Some("m"), None)) = process.receive(events, 0)
  let assert Ok(types.Started("msg_1")) = process.receive(events, 0)
  let thread_type = decode.at(["thread", "type"], decode.string)
  case mode {
    types.ContinueThread(_) -> {
      let assert Ok(delta) = process.receive(seen, 0)
      assert json.parse(http_request.text(delta), thread_type) == Ok("continue")
    }
    types.StartThread -> Nil
  }
  let assert Ok(create) = process.receive(seen, 0)
  let assert Ok(plain) = process.receive(seen, 0)
  assert dict.get(create.headers, "anthropic-beta")
    == Ok("message-threads-2026-08-12")
  assert dict.get(plain.headers, "anthropic-beta") == Error(Nil)
  let create_body = http_request.text(create)
  let plain_body = http_request.text(plain)
  assert json.parse(create_body, thread_type) == Ok("create")
  let assert Error(_) =
    json.parse(plain_body, decode.at(["thread"], decode.dynamic))
  list.each(["messages", "system", "tools", "tool_choice"], fn(field) {
    let decoder = decode.at([field], decode.dynamic)
    let assert Ok(value) = json.parse(create_body, decoder)
    assert json.parse(plain_body, decoder) == Ok(value)
  })
  assert string.contains(plain_body, "\"text\":\"old user\"")
  assert string.contains(plain_body, "\"text\":\"new two\"")
  // The proxy keeps that reply without a thread, so the next request of its
  // chain starts one rather than continuing one that was never created.
  let first =
    proxy_request("{\"model\":\"claude/claude-haiku-4-5\",\"input\":\"hi\"}")
  let assert Ok(first) = responses.prepare(first, [], dict.new(), "resp_1")
  let kept = responses.kept(first, turn)
  assert kept.thread == None
  let next =
    proxy_request(
      "{\"model\":\"claude/claude-haiku-4-5\",\"previous_response_id\":\"resp_1\",\"input\":\"again\"}",
    )
  let assert Ok(next) = responses.prepare(next, [kept], dict.new(), "resp_2")
  let thread = next.completion.request.options.thread
  assert thread == Some(types.StartThread)
  let options = types.Options(..request.options, thread:)
  let assert Ok(turn) =
    wire.stream(
      None,
      client,
      types.Request(..request, options:),
      [],
      None,
      fn(_) { types.Continue },
    )
  assert turn.thread == Some("msg_1")
  let assert Ok(again) = process.receive(seen, 0)
  assert process.receive(seen, 0) == Error(Nil)
  assert json.parse(http_request.text(again), thread_type) == Ok("create")
}

fn proxy_request(body: String) -> responses.Request {
  let assert Ok(raw) = json.parse(body, decode.dynamic)
  let assert Ok(request) = responses.parse(raw)
  request
}

pub fn an_unrelated_messages_404_is_not_replayed_test() -> Nil {
  use client, seen <- with_thread_server([
    #(
      404,
      "application/json",
      "{\"error\":{\"type\":\"not_found_error\",\"message\":\"unknown model\"}}",
    ),
  ])
  let events = process.new_subject()
  let assert Error(types.Refused(_, Some(404), "unknown model")) =
    wire.stream(None, client, thread_request(), [], None, fn(event) {
      process.send(events, event)
      types.Continue
    })
  let assert Ok(types.Responded(404)) = process.receive(events, 0)
  let assert Ok(types.RefusalHeaders(404, _)) = process.receive(events, 0)
  let assert Ok(_) = process.receive(seen, 0)
  assert process.receive(seen, 0) == Error(Nil)
}

fn thread_request() -> types.Request {
  types.Request(
    "claude/claude-haiku-4-5",
    Some("be brief"),
    [
      types.User("old user"),
      types.Assistant("old assistant"),
      types.User("another user"),
      types.Assistant("latest assistant"),
      types.User("new one"),
      types.User("new two"),
    ],
    [types.Tool("lookup", "finds", json.object([]), False)],
    Some(64),
    types.Options(
      ..types.defaults,
      cache: False,
      tool_choice: Some(types.NamedTool("lookup")),
      thread: Some(types.ContinueThread("msg_previous")),
    ),
  )
}

fn with_thread_server(
  responses: List(#(Int, String, String)),
  run: fn(albedo_openai.Client, Subject(http_request.Request)) -> Nil,
) -> Nil {
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let seen = process.new_subject()
  let server =
    process.spawn_unlinked(fn() {
      list.each(responses, fn(response) {
        let assert Ok(socket) = tcp.accept(listener)
        let assert Ok(request) = http_request.read(socket, 10_000)
        assert request.path == "/v1/messages"
        process.send(seen, request)
        let assert Ok(Nil) =
          tcp.send(
            socket,
            http_request.response(
              response.0,
              [#("content-type", response.1)],
              bit_array.from_string(response.2),
            ),
          )
        let _ = tcp.close(socket)
      })
      let _ = tcp.close(listener)
    })
  use <- albedo_protect.finally(after: fn() {
    let _ = tcp.close(listener)
    process.kill(server)
  })
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let client = albedo_openai.client(types.ChatCompletions, url, "test-key")
  run(albedo_openai.Client(..client, timeout_ms: 1000), seen)
}

/// Answers each connection's one request: a file id for an upload, a
/// finished stream for Messages, reporting the path and body to `seen`.
fn serve(listener: tcp.Socket, seen: Subject(#(String, String))) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  let assert Ok(request) = http_request.read(socket, 10_000)
  assert request.method == "POST"
  process.send(seen, #(request.path, albedo_bytes.utf8_lossy(request.body)))
  let #(kind, body) = case request.path {
    "/v1/files" -> #("application/json", "{\"id\":\"file_gw\"}")
    _ -> #("text/event-stream", stream)
  }
  let assert Ok(Nil) =
    tcp.send(
      socket,
      http_request.response(
        200,
        [#("content-type", kind)],
        bit_array.from_string(body),
      ),
    )
  let _ = tcp.close(socket)
  serve(listener, seen)
}
