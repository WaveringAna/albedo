//// The agent connection against a real child process: a small Python peer
//// that answers, notifies, asks back, misbehaves, and exits on request.

import albedo/agent/acp_client/connection
import albedo/agent/acp_client/jsonrpc
import albedo_ports/subprocess
import albedo_sdk/local_agent
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/string

const peer =
  "
import json, os, sys
def send(message):
    sys.stdout.write(json.dumps(message) + '\\n')
    sys.stdout.flush()
for line in sys.stdin:
    m = json.loads(line)
    method, i = m.get('method'), m.get('id')
    if method == 'echo':
        send({'jsonrpc': '2.0', 'id': i, 'result': m['params']})
    elif method == 'where':
        send({'jsonrpc': '2.0', 'id': i, 'result': {'given': os.environ.get('ALBEDO_FAKE'), 'cwd': os.getcwd()}})
    elif method == 'announce':
        send({'jsonrpc': '2.0', 'method': 'session/update', 'params': m['params']})
        send({'jsonrpc': '2.0', 'id': i, 'result': None})
    elif method == 'ask':
        send({'jsonrpc': '2.0', 'id': 'q1', 'method': 'session/request_permission', 'params': {'n': 1}})
        answer = json.loads(sys.stdin.readline())
        send({'jsonrpc': '2.0', 'id': i, 'result': answer.get('result', answer.get('error'))})
    elif method == 'noise':
        print('starting up...')
        send({'jsonrpc': '2.0', 'id': i, 'result': 'ok'})
    elif method == 'big':
        send({'jsonrpc': '2.0', 'id': i, 'result': 'x' * 3000000})
    elif method == 'fail':
        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32000, 'message': 'nope'}})
    elif method == 'exit':
        sys.exit(3)
"

fn start() -> #(connection.Connection, Subject(connection.Event)) {
  let assert Ok(python) = subprocess.on_path("python3")
  let events = process.new_subject()
  let assert Ok(agent) =
    connection.start(
      connection.Launch(python, ["-c", peer], [#("ALBEDO_FAKE", "yes")], "/"),
      process.self(),
      events,
    )
  #(agent, events)
}

fn ask(
  agent: connection.Connection,
  method: String,
  params: json.Json,
) -> Result(decode.Dynamic, connection.Failure) {
  connection.call(agent, method, params) |> connection.await(10_000)
}

fn gone(agent: connection.Connection) -> Bool {
  let monitor = process.monitor(connection.pid(agent))
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  process.selector_receive(selector, 10_000) == Ok(Nil)
}

pub fn calls_notifications_and_agent_requests_cross_one_pipe_test() -> Nil {
  let #(agent, events) = start()
  let assert Ok(echoed) = ask(agent, "echo", json.object([#("a", json.int(1))]))
  assert decode.run(echoed, decode.at(["a"], decode.int)) == Ok(1)

  // The launch's variable and directory reach the child.
  let assert Ok(place) = ask(agent, "where", json.null())
  assert decode.run(place, decode.at(["given"], decode.string)) == Ok("yes")
  assert decode.run(place, decode.at(["cwd"], decode.string)) == Ok("/")

  let assert Ok(_) = ask(agent, "announce", json.object([#("k", json.int(2))]))
  let assert Ok(local_agent.Notified("session/update", params)) =
    process.receive(events, 10_000)
  assert decode.run(params, decode.at(["k"], decode.int)) == Ok(2)

  // A new listener takes over what the agent sends.
  let later = process.new_subject()
  connection.listen(agent, later)
  let assert Ok(_) = ask(agent, "announce", json.object([#("k", json.int(3))]))
  let assert Ok(local_agent.Notified(_, params)) =
    process.receive(later, 10_000)
  assert decode.run(params, decode.at(["k"], decode.int)) == Ok(3)
  connection.listen(agent, events)

  // The agent asks back mid-call, and the call ends with what it was told.
  let asking = connection.call(agent, "ask", json.null())
  let assert Ok(local_agent.Requested(id, "session/request_permission", _)) =
    process.receive(events, 10_000)
  assert id == local_agent.TextId("q1")
  connection.answer(agent, id, json.string("granted"))
  let assert Ok(told) = connection.await(asking, 10_000)
  assert decode.run(told, decode.string) == Ok("granted")

  let asking = connection.call(agent, "ask", json.null())
  let assert Ok(local_agent.Requested(id, _, _)) =
    process.receive(events, 10_000)
  connection.refuse(agent, id, jsonrpc.method_not_found, "no")
  let assert Ok(told) = connection.await(asking, 10_000)
  assert decode.run(told, decode.at(["code"], decode.int))
    == Ok(jsonrpc.method_not_found)

  // A stray stdout line is skipped, and a line over one chunk is joined.
  let assert Ok(after_noise) = ask(agent, "noise", json.null())
  assert decode.run(after_noise, decode.string) == Ok("ok")
  let assert Ok(big) = ask(agent, "big", json.null())
  assert decode.run(big, decode.string) |> result_length == 3_000_000

  let assert Error(local_agent.Refused(-32_000, "nope")) =
    ask(agent, "fail", json.null())
  connection.notify(agent, "ignored", json.null())
  connection.close(agent)
  assert gone(agent)
}

fn result_length(text: Result(String, List(decode.DecodeError))) -> Int {
  let assert Ok(text) = text
  bit_array.byte_size(bit_array.from_string(text))
}

pub fn an_agent_that_exits_fails_its_waiting_call_test() -> Nil {
  let #(agent, events) = start()
  let assert Error(local_agent.Gone(reason)) = ask(agent, "exit", json.null())
  assert string.contains(reason, "exited")
  let assert Ok(local_agent.Ended(_)) = process.receive(events, 10_000)
  assert gone(agent)
}

pub fn the_agent_ends_with_its_owner_test() -> Nil {
  let assert Ok(python) = subprocess.on_path("python3")
  let started = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let assert Ok(agent) =
        connection.start(
          connection.Launch(python, ["-c", peer], [], "/"),
          process.self(),
          process.new_subject(),
        )
      process.send(started, agent)
      process.sleep_forever()
    })
  let assert Ok(agent) = process.receive(started, 10_000)
  process.kill(owner)
  assert gone(agent)
}

pub fn a_program_that_cannot_start_is_an_error_test() -> Nil {
  let assert Error(_) =
    connection.start(
      connection.Launch("/nonexistent/albedo-agent", [], [], "/"),
      process.self(),
      process.new_subject(),
    )
  Nil
}
