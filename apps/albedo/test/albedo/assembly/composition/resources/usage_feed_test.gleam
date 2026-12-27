//// The usage-feed driver against a fake usage CLI (ALBEDO_USAGE_CORE), a
//// local HTTP endpoint and a command that dumps its own environment. The
//// daemon has no route for quota yet, so no e2e scenario can reach this loop;
//// the bugs it catches are the host half drifting from the core's protocol:
//// the credential landing in argv instead of stdin, responses not replayed,
//// or the command environment growing beyond the allowlist.

import albedo/support/scratch
import albedo/support/tcp
import albedo_clock
import albedo_env
import albedo_file
import albedo_ports/subprocess
import albedo_property/poll
import albedo_protect
import albedo_sdk/usage_feed
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should

/// A fake usage CLI, a local HTTP endpoint and a command whose whole job is
/// to dump the environment it ran with: the three things usage_feed's loop
/// has to get right (envelope on stdin, responses replayed, allowlist on
/// commands) without a real provider, a real credential or the network.
/// ALBEDO_USAGE_CORE points the driver's binary resolution at the fake, so
/// the daemon is never involved.
pub opaque type Fake {
  Fake(dir: String, listener: tcp.Socket, server: Pid, queries: Subject(Query))
}

type Query =
  Subject(List(String))

/// The registered name held from `start_fake` to `stop_fake`. eunit runs a
/// module's tests in parallel, and ALBEDO_USAGE_CORE is one global
/// environment variable, so the fakes must not overlap. The death of a
/// crashed test process releases the name.
const lock = "albedo_usage_fake"

fn start_fake() -> Result(Fake, Nil) {
  await_lock()
  let dir = scratch.directory("albedo-usage-")
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Reuseaddr(True),
      tcp.Packet(tcp.Raw),
    ])
  let ready = process.new_subject()
  let server =
    process.spawn_unlinked(fn() {
      let queries = process.new_subject()
      process.send(ready, queries)
      serve(listener, queries, [])
    })
  let assert Ok(queries) = process.receive(ready, 10_000)
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/usage"
  let path = albedo_file.join(dir, _)
  let _ =
    scratch.write(
      dir,
      "usage",
      fake_usage(
        url,
        path("env-dump.sh"),
        path("trickle.sh"),
        path("envelope.txt"),
      ),
    )
  let _ =
    scratch.write(
      dir,
      "env-dump.sh",
      "#!/bin/sh\nenv >" <> path("env.txt") <> "\necho dumped\n",
    )
  // Prints its own pid, then a line forever: a command that always has
  // output but never exits, for the deadline-kill test.
  let _ =
    scratch.write(
      dir,
      "trickle.sh",
      "#!/bin/sh\necho $$ >"
        <> path("trickle.pid")
        <> "\nwhile true; do\n  echo tick\n  sleep 0.2\ndone\n",
    )
  list.each(["usage", "env-dump.sh", "trickle.sh"], scratch.chmod(dir, _, 0o755))
  albedo_env.set("ALBEDO_USAGE_CORE", path("usage"))
  albedo_env.set("ALBEDO_USAGE_TEST_CANARY", "leak")
  Ok(Fake(dir:, listener:, server:, queries:))
}

fn stop_fake(fake: Fake) -> Nil {
  process.kill(fake.server)
  let _ = tcp.close(fake.listener)
  albedo_env.unset("ALBEDO_USAGE_CORE")
  albedo_env.unset("ALBEDO_USAGE_TEST_CANARY")
  scratch.cleanup(fake.dir)
  let _ = albedo_protect.rescue(fn() { unregister(atom.create(lock)) })
  Nil
}

fn await_lock() -> Nil {
  let name = atom.create(lock)
  let holder = whereis(name)
  case holder == atom.to_dynamic(atom.create("undefined")) {
    False -> {
      let monitor = process.monitor(as_pid(holder))
      let assert Ok(Nil) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(15_000)
        as "another usage fake held the lock for 15 s"
      await_lock()
    }
    True ->
      case albedo_protect.rescue(fn() { register(name, process.self()) }) {
        Ok(True) -> Nil
        _ -> await_lock()
      }
  }
}

fn fake_envelope(fake: Fake) -> String {
  read(fake, "envelope.txt")
}

fn fake_env_dump(fake: Fake) -> String {
  read(fake, "env.txt")
}

fn read(fake: Fake, name: String) -> String {
  case albedo_file.read(albedo_file.join(fake.dir, name)) {
    Ok(bytes) -> bit_array.to_string(bytes) |> result.unwrap("")
    Error(Nil) -> ""
  }
}

/// The request lines the endpoint has answered, oldest first.
fn fake_request_line(fake: Fake) -> List(String) {
  let reply = process.new_subject()
  process.send(fake.queries, reply)
  process.receive(reply, 10_000) |> result.unwrap([])
}

/// Points resolution at a path that does not exist: the override must be
/// authoritative, never silently falling back to PATH.
fn break_binary(fake: Fake) -> Nil {
  albedo_env.set("ALBEDO_USAGE_CORE", albedo_file.join(fake.dir, "not-there"))
}

fn mono_ms() -> Int {
  albedo_clock.monotonic_ms()
}

/// The trickle command is killed on timeout, not orphaned: its pid stops
/// answering signal 0. The VM reaps its port children asynchronously, so
/// the check polls for up to 10 seconds rather than asserting the first
/// probe.
fn trickle_pid_gone(fake: Fake) -> Bool {
  case int.parse(string.trim(read(fake, "trickle.pid"))) {
    Ok(pid) -> gone(int.to_string(pid), 200)
    Error(Nil) -> False
  }
}

fn gone(pid: String, probes: Int) -> Bool {
  poll.eventually(probes * 50, 50, fn() { signal(pid) != 0 })
}

/// The exit status of `kill -0 pid`: 0 while the process exists.
fn signal(pid: String) -> Int {
  let assert Ok(kill) = subprocess.on_path("kill")
    as "kill executable not found in PATH"
  case subprocess.run(kill, ["-0", pid], None, [], 10_000, None) {
    subprocess.Exited(status, _) -> status
    subprocess.TimedOut -> 0
  }
}

/// The fake core speaks the real protocol: one envelope line in (the whole
/// history, on stdin), one step line out, and the provider name decides
/// what kind of feed it is. The default feed answers round one with an
/// http request and a command, and round two with a report built from the
/// http body, so the loop, the envelope and the command environment are
/// all load-bearing.
fn fake_usage(
  url: String,
  dump: String,
  trickle: String,
  envelope_log: String,
) -> String {
  "#!/usr/bin/env python3
import json, sys
line = sys.stdin.readline()
open(" <> quote(envelope_log) <> ", 'a').write(line)
envelope = json.loads(line)
provider = envelope.get('provider')
responses = envelope.get('responses', [])
if provider == 'endless':
    step = {'requests': [{'kind': 'command', 'command': 'true', 'args': []}]}
elif provider == 'broken':
    step = {'report': {'limits': [], 'error': 'the provider is unreachable'}}
elif provider == 'trickle':
    if responses:
        status = responses[-1][0]['status']
        step = {'report': {'limits': [], 'error': 'command answered %d' % status}}
    else:
        step = {'requests': [
            {'kind': 'command', 'command': " <> quote(trickle) <> ", 'args': [],
             'timeoutMs': 1000}]}
elif provider == 'missing-command' and responses:
    status = responses[-1][0]['status']
    step = {'report': {'limits': [], 'error': 'command answered %d' % status}}
elif responses:
    body = json.loads(responses[-1][0]['body'])
    step = {'report': {
        'accountId': 'acct-1', 'email': 'dawn@example.com', 'planType': 'token',
        'limits': [{'id': 'five_hour', 'label': 'Session',
                    'usedPercent': body['pct'], 'windowLabel': '5h window',
                    'windowSeconds': 18000, 'resetsAt': 1893456000000,
                    'status': 'ok'}],
        'error': None}}
elif provider == 'missing-command':
    step = {'requests': [
        {'kind': 'command', 'command': 'no-such-binary-xyz', 'args': []}]}
else:
    step = {'requests': [
        {'kind': 'http', 'method': 'GET', 'url': " <> quote(url) <> ",
         'headers': [['accept', 'application/json']]},
        {'kind': 'command', 'command': " <> quote(dump) <> ", 'args': [],
         'timeoutMs': 5000}]}
print(json.dumps(step))
"
}

fn quote(text: String) -> String {
  "'" <> text <> "'"
}

/// Answers each request with a fixed usage body, recording its request
/// line, and each query with the lines so far.
fn serve(
  listener: tcp.Socket,
  queries: Subject(Query),
  lines: List(String),
) -> Nil {
  case process.receive(queries, 0) {
    Ok(reply) -> process.send(reply, list.reverse(lines))
    Error(Nil) -> Nil
  }
  case tcp.accept_within(listener, 200) {
    Ok(socket) ->
      case read_head(socket, <<>>) {
        Ok(head) -> {
          let assert Ok(head) = bit_array.to_string(head)
          let assert [line, ..] = string.split(head, "\r\n")
          let body = "{\"pct\":37}"
          let _ =
            tcp.send(
              socket,
              bit_array.from_string(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
                <> int.to_string(string.code_unit_size(body))
                <> "\r\n\r\n"
                <> body,
              ),
            )
          let _ = tcp.close(socket)
          serve(listener, queries, [line, ..lines])
        }
        Error(_) -> {
          let _ = tcp.close(socket)
          serve(listener, queries, lines)
        }
      }
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("timeout")) {
        True -> serve(listener, queries, lines)
        False -> Nil
      }
  }
}

fn read_head(socket: tcp.Socket, read: BitArray) -> Result(BitArray, Dynamic) {
  case has_end_of_head(read, 0) {
    True -> Ok(read)
    False ->
      case tcp.recv(socket, 0, 10_000) {
        Ok(bytes) -> read_head(socket, <<read:bits, bytes:bits>>)
        Error(reason) -> Error(reason)
      }
  }
}

fn has_end_of_head(bytes: BitArray, from: Int) -> Bool {
  case bit_array.slice(bytes, from, 4) {
    Ok(<<"\r\n\r\n">>) -> True
    Ok(_) -> has_end_of_head(bytes, from + 1)
    Error(Nil) -> False
  }
}

@external(erlang, "erlang", "whereis")
fn whereis(name: atom.Atom) -> Dynamic

@external(erlang, "erlang", "register")
fn register(name: atom.Atom, pid: Pid) -> Bool

@external(erlang, "erlang", "unregister")
fn unregister(name: atom.Atom) -> Bool

@external(erlang, "gleam@function", "identity")
fn as_pid(holder: Dynamic) -> Pid

fn credential() -> json.Json {
  json.object([
    #("kind", json.string("oauth")),
    #("access", json.string("tok_n0t_a_real_secret")),
  ])
}

pub fn fetch_runs_http_and_command_rounds_test() -> Nil {
  let assert Ok(fake) = start_fake()
  let assert Ok(report) = usage_feed.fetch("fake", credential(), 1_234_567_890)
  // The fake core built the report from the real HTTP response body, which
  // only the loop could have delivered.
  report.account_id |> should.equal(Some("acct-1"))
  report.email |> should.equal(Some("dawn@example.com"))
  report.plan |> should.equal(Some("token"))
  report.error |> should.equal(None)
  let assert [limit] = report.limits
  limit.id |> should.equal("five_hour")
  limit.label |> should.equal("Session")
  limit.used_percent |> should.equal(Some(37.0))
  limit.window_label |> should.equal(Some("5h window"))
  limit.window_seconds |> should.equal(Some(18_000))
  limit.resets_at |> should.equal(Some(1_893_456_000_000))
  limit.scope |> should.equal(None)
  limit.status |> should.equal("ok")
  // The HTTP request went through albedo's HTTP client to the local endpoint.
  fake_request_line(fake) |> should.equal(["GET /usage HTTP/1.1"])
  // The envelope crossed on stdin, never argv: both logged rounds carry the
  // provider, the credential and nowMs, and the second replays the responses.
  let envelope = fake_envelope(fake)
  envelope |> string.contains("\"provider\":\"fake\"") |> should.be_true
  envelope |> string.contains("tok_n0t_a_real_secret") |> should.be_true
  envelope |> string.contains("\"nowMs\":1234567890") |> should.be_true
  envelope |> string.contains("\"responses\":[]") |> should.be_true
  envelope |> string.contains("\"status\":200") |> should.be_true
  // The command ran with only the allowed environment: no canary, and the
  // resolver override itself never reached the child.
  let dumped = fake_env_dump(fake)
  dumped |> string.contains("ALBEDO_USAGE_TEST_CANARY") |> should.be_false
  dumped |> string.contains("ALBEDO_USAGE_CORE") |> should.be_false
  dumped |> string.contains("PATH=") |> should.be_true
  dumped |> string.contains("HOME=") |> should.be_true
  stop_fake(fake)
}

pub fn a_provider_error_is_data_not_a_driver_failure_test() -> Nil {
  let assert Ok(fake) = start_fake()
  let assert Ok(report) = usage_feed.fetch("broken", credential(), 0)
  report.error |> should.equal(Some("the provider is unreachable"))
  report.limits |> should.equal([])
  report.account_id |> should.equal(None)
  stop_fake(fake)
}

pub fn a_feed_that_never_reports_is_a_driver_failure_test() -> Nil {
  let assert Ok(fake) = start_fake()
  let assert Error(message) = usage_feed.fetch("endless", credential(), 0)
  message |> string.contains("did not finish in 6 rounds") |> should.be_true
  stop_fake(fake)
}

pub fn a_missing_binary_is_a_driver_failure_test() -> Nil {
  let assert Ok(fake) = start_fake()
  break_binary(fake)
  let assert Error(message) = usage_feed.fetch("fake", credential(), 0)
  message |> string.contains("usage is not built") |> should.be_true
  stop_fake(fake)
}

pub fn a_command_off_path_answers_126_test() -> Nil {
  let assert Ok(fake) = start_fake()
  // The fake core asks for a command that does not exist; the feed routes
  // around a non-zero status, so the report still arrives.
  let assert Ok(report) = usage_feed.fetch("missing-command", credential(), 0)
  report.error |> should.equal(Some("command answered 126"))
  stop_fake(fake)
}

pub fn a_trickling_command_hits_its_deadline_and_is_killed_test() -> Nil {
  let assert Ok(fake) = start_fake()
  // The trickle command always has output but never exits: an idle timeout
  // would let it run forever, so only the deadline across chunks ends it.
  let started = mono_ms()
  let assert Ok(report) = usage_feed.fetch("trickle", credential(), 0)
  let elapsed = mono_ms() - started
  report.error |> should.equal(Some("command answered 126"))
  // The request's 1s timeoutMs is honoured, not the 15s default.
  should.be_true(elapsed < 4000)
  // And the child was killed, not orphaned with closed pipes.
  trickle_pid_gone(fake) |> should.be_true
  stop_fake(fake)
}
