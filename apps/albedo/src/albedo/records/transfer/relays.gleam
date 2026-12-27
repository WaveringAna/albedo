//// Moves and forwarded mail use one framed relay. The relay runs on the
//// source for a paired machine, or on the target over SSH. Only the target
//// reads its daemon token.

import albedo/platform/host/environment
import albedo/platform/host/process_name
import albedo/platform/host/python_tree
import albedo/records/transfer/transfers.{type Refusal, Refusal}
import albedo/workspace/ssh
import albedo_clock
import albedo_file
import albedo_file/info
import albedo_ports
import albedo_sdk/hosts
import albedo_sdk/location
import albedo_sdk/settings
import albedo_sdk/transfer
import albedo_wire_http as http
import albedo_wire_operations as ops
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string

/// Resolve the alias only when accepting a new move. Later retries and mail
/// must still address the same machine if the alias changes or is revoked.
pub fn destination(home: String, target: String) -> Result(String, Refusal) {
  case target {
    "iroh://" <> rest -> {
      use #(name, path) <- result.try(split_mesh(rest))
      case endpoint_id(name) {
        True -> Ok("iroh://" <> name <> path)
        False -> paired(home, name, path)
      }
    }
    _ -> {
      use #(_, parsed) <- result.try(remote(target))
      let name = host_name(parsed)
      case info.read_link(home <> "/iroh/peers/" <> name), parsed {
        Error(info.Missing), _ -> Ok(location.to_string(parsed))
        _, location.Remote(None, _, path) -> paired(home, name, path)
        _, _ ->
          Error(Refusal("invalid_request", "omit the user for a paired machine"))
      }
    }
  }
}

fn split_mesh(rest: String) -> Result(#(String, String), Refusal) {
  let invalid =
    Refusal("invalid_request", "expected iroh://machine/absolute/path")
  use #(name, path) <- result.try(
    string.split_once(rest, "/") |> result.replace_error(invalid),
  )
  case location.parse(name <> ":/" <> path) {
    Ok(location.Remote(None, host, path)) if host == name -> Ok(#(host, path))
    _ -> Error(invalid)
  }
}

fn endpoint_id(value: String) -> Bool {
  string.code_unit_size(value) == 64
  && list.all(string.to_graphemes(value), string.contains("0123456789abcdef", _))
}

fn paired(home: String, name: String, path: String) -> Result(String, Refusal) {
  let invalid =
    Refusal("invalid_request", "no valid paired identity for " <> name)
  use bytes <- result.try(
    albedo_file.read_within(home <> "/iroh/peers", name <> "/id", 65)
    |> result.replace_error(invalid),
  )
  use id <- result.try(
    bit_array.to_string(bytes) |> result.replace_error(invalid),
  )
  let id = string.trim_end(id)
  case endpoint_id(id) {
    True -> Ok("iroh://" <> id <> path)
    False -> Error(invalid)
  }
}

/// The paired name of a pinned machine id. Returns `host` unchanged when it
/// is not an id or no pairing here names it.
pub fn label(home: String, host: String) -> String {
  use <- bool.guard(!endpoint_id(host), host)
  info.list(home <> "/iroh/peers")
  |> result.unwrap([])
  |> list.find(fn(name) { paired(home, name, "") == Ok("iroh://" <> host) })
  |> result.unwrap(host)
}

/// Decode a stored target without reading the current alias directory.
pub fn remote(target: String) -> Result(#(String, location.Location), Refusal) {
  case target {
    "iroh://" <> rest -> {
      use #(id, path) <- result.try(split_mesh(rest))
      case endpoint_id(id) {
        True -> Ok(#("iroh://" <> id, location.Remote(None, id, path)))
        False ->
          Error(Refusal("invalid_request", "expected a pinned machine id"))
      }
    }
    _ -> ssh_location(target)
  }
}

fn ssh_location(
  target: String,
) -> Result(#(String, location.Location), Refusal) {
  let invalid = Refusal("invalid_request", "target must be host:/absolute/path")
  use parsed <- result.try(
    location.parse(target) |> result.map_error(Refusal("invalid_request", _)),
  )
  case parsed, location.ssh_target(parsed) {
    location.Remote(..), Ok(ssh_target) -> Ok(#(ssh_target, parsed))
    _, _ -> Error(invalid)
  }
}

/// The host or machine id of a move target.
pub fn target_host(target: String) -> String {
  remote(target)
  |> result.map(fn(found) { host_name(found.1) })
  |> result.unwrap(target)
}

pub fn host_name(target: location.Location) -> String {
  case target {
    location.Remote(_, host, _) -> host
    location.Local(path) -> path
  }
}

/// A connection to another daemon: its home, and how to send it one HTTP
/// call and close it. `connect` starts a relay; a test makes one that
/// calls an in-process daemon.
pub type Relay {
  Relay(
    home: String,
    send: fn(String, String, String, BitArray, Int) ->
      Result(#(Int, BitArray), Trouble),
    close: fn() -> Nil,
  )
}

/// How a move or forwarding reaches a daemon: `connect`'s arguments, the
/// endpoint and host, the ssh and relay deadlines, and a progress callback.
pub type Connector =
  fn(String, String, Int, Int, fn(String) -> Nil) -> Result(Relay, Trouble)

/// Why a step did not finish: the target out of reach (tried again for as
/// long as it takes), a step that failed in a way a retry may fix (tried a
/// few times), or a refusal that ends the move.
pub type Trouble {
  Transport(String)
  Flaky(String)
  Refused(Refusal)
}

pub const call_ms = 120_000

/// The relay to the daemon a move target names, checked to speak this
/// daemon's transfer protocol.
pub fn reach(
  target: String,
  ssh_ms: Int,
  relay_ms: Int,
) -> Result(Relay, Trouble) {
  use #(ssh_target, parsed) <- result.try(
    remote(target) |> result.map_error(Refused),
  )
  let host = host_name(parsed)
  use relay <- result.try(connect(
    ssh_target,
    host,
    ssh_ms,
    relay_ms,
    unobserved,
  ))
  let checked = {
    use theirs <- result.try(target_protocol(relay, call_ms))
    compatible(host, theirs) |> result.map_error(Refused)
  }
  case checked {
    Ok(_) -> Ok(relay)
    Error(trouble) -> {
      close(relay)
      Error(trouble)
    }
  }
}

/// What a trouble says, for a person.
pub fn describe(trouble: Trouble) -> String {
  case trouble {
    Transport(why) | Flaky(why) -> why
    Refused(refusal) -> refusal.detail
  }
}

/// The `waiting` of a connect nobody watches.
pub fn unobserved(_reason: String) -> Nil {
  Nil
}

/// The relay to the daemon on `host`, telling `waiting` what it waits on
/// before each step. A host that can't run albedo's python is refused; one
/// out of reach or needing a sign-in is tried again.
pub fn connect(
  endpoint: String,
  host: String,
  ssh_ms: Int,
  relay_ms: Int,
  waiting: fn(String) -> Nil,
) -> Result(Relay, Trouble) {
  let opened = case endpoint {
    "iroh://" <> id -> {
      waiting("connecting to " <> host <> " over the mesh")
      open_mesh(id, relay_ms) |> result.map_error(Transport)
    }
    _ -> open_ssh(endpoint, host, ssh_ms, waiting)
  }
  use port <- result.try(opened)
  use hello <- result.try(
    frame(port, albedo_clock.monotonic_ms() + relay_ms)
    |> result.map_error(fn(why) {
      close_port(port)
      Transport("can't reach the albedo daemon on " <> host <> ": " <> why)
    }),
  )
  greet(port, host, hello)
}

const framing = [
  albedo_ports.Binary,
  albedo_ports.Packet(4),
  albedo_ports.ExitStatus,
  albedo_ports.UseStdio,
  albedo_ports.Hide,
]

fn open_mesh(id: String, timeout_ms: Int) -> Result(Port, String) {
  use #(python, kernel) <- result.try(
    python_tree.local_paths()
    |> result.map_error(fn(error) {
      let python_tree.Unavailable(reason) = error
      reason
    }),
  )
  let script =
    albedo_file.join(albedo_file.dirname(kernel), "albedo_transfer_relay.py")
  albedo_ports.start(process_name.python(python, "transfer"), [
    albedo_ports.Args([
      "-I",
      "-u",
      script,
      "--mesh",
      settings.home(),
      id,
      int.to_string(timeout_ms),
    ]),
    albedo_ports.Env(environment.clean()),
    ..framing
  ])
}

fn open_ssh(
  ssh_target: String,
  host: String,
  ssh_ms: Int,
  waiting: fn(String) -> Nil,
) -> Result(Port, Trouble) {
  waiting("connecting to " <> host <> " over ssh")
  use found <- result.try(
    ssh.reach(ssh_target, ssh_ms)
    |> result.map_error(fn(failure) {
      case failure {
        hosts.Unsupported(_) ->
          Refused(Refusal("host_unsupported", hosts.describe(host, failure)))
        _ -> Transport(hosts.describe(host, failure))
      }
    }),
  )
  let commands = found.commands
  waiting("starting the relay to the albedo daemon on " <> host)
  ssh.open_remote(commands.argv, commands.relay, commands.auth_sock, framing)
  |> result.map_error(fn(why) {
    Transport("can't reach the albedo daemon on " <> host <> ": " <> why)
  })
}

fn greet(port: Port, host: String, hello: BitArray) -> Result(Relay, Trouble) {
  let greeting = {
    use error <- decode.optional_field(
      "error",
      None,
      decode.optional(decode.string),
    )
    use home <- decode.optional_field(
      "home",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(error, home))
  }
  case
    bit_array.to_string(hello)
    |> result.try(fn(text) {
      json.parse(text, greeting) |> result.replace_error(Nil)
    })
  {
    Ok(#(None, Some(home))) ->
      Ok(
        Relay(
          home:,
          send: fn(method, path, content_type, body, timeout_ms) {
            send(port, method, path, content_type, body, timeout_ms)
          },
          close: fn() { close_port(port) },
        ),
      )
    Ok(#(Some(error), _)) -> {
      close_port(port)
      Error(Transport("no albedo daemon on " <> host <> ": " <> error))
    }
    _ -> {
      close_port(port)
      Error(Transport("the relay on " <> host <> " answered badly"))
    }
  }
}

/// The target's Python relay supplies its loopback bearer after the SSH
/// hop. Only method, relative URL, content type and bytes cross the port.
fn call(
  relay: Relay,
  op: ops.Operation,
  args: List(http.Argument),
  body: http.Body,
  timeout_ms: Int,
) -> Result(#(Int, BitArray), Trouble) {
  let local = ops.Operation(..op, security: [])
  use request <- result.try(
    http.request(local, "", args, body, [])
    |> result.replace_error(
      Refused(Refusal(
        "invalid_request",
        "could not encode the request for " <> op.id,
      )),
    ),
  )
  let #(content_type, bytes) = case request.body {
    http.Empty -> #("", <<>>)
    http.Body(content_type, bytes) -> #(content_type, bytes)
  }
  relay.send(request.method, request.url, content_type, bytes, timeout_ms)
}

/// One HTTP call over a relay's port.
fn send(
  port: Port,
  method: String,
  path: String,
  content_type: String,
  body: BitArray,
  timeout_ms: Int,
) -> Result(#(Int, BitArray), Trouble) {
  let header =
    json.object([
      #("method", json.string(method)),
      #("path", json.string(path)),
      #("content_type", json.string(content_type)),
      #("timeout", json.int(timeout_ms / 1000)),
    ])
    |> json.to_string
    |> bit_array.from_string
  use #(answer, bytes) <- result.try(
    relay_call(port, header, body, timeout_ms)
    |> result.map_error(Transport),
  )
  let decoder = {
    use status <- decode.optional_field("status", 0, decode.int)
    use error <- decode.optional_field("error", "", decode.string)
    decode.success(#(status, error))
  }
  case
    bit_array.to_string(answer)
    |> result.try(fn(text) {
      json.parse(text, decoder) |> result.replace_error(Nil)
    })
  {
    Ok(#(status, _)) if status > 0 -> Ok(#(status, bytes))
    Ok(#(_, error)) -> Error(Transport(error))
    Error(_) -> Error(Transport("the relay answered badly"))
  }
}

pub fn call_json(
  relay: Relay,
  op: ops.Operation,
  args: List(http.Argument),
  body: http.Body,
  timeout_ms: Int,
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  use answer <- result.try(call(relay, op, args, body, timeout_ms))
  answered(op, answer, decoder)
}

/// Moves check the protocol before decoding even a refusal. This preserves
/// the advice about which host to update when the other daemon is older.
pub fn ask(
  relay: Relay,
  host: String,
  op: ops.Operation,
  args: List(http.Argument),
  body: http.Body,
  timeout_ms: Int,
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  use answer <- result.try(exchange(relay, host, op, args, body, timeout_ms))
  answered(op, answer, decoder)
}

/// Some activation refusals carry profile choices that the source needs.
pub fn exchange(
  relay: Relay,
  host: String,
  op: ops.Operation,
  args: List(http.Argument),
  body: http.Body,
  timeout_ms: Int,
) -> Result(#(Int, BitArray), Trouble) {
  call(relay, op, args, body, timeout_ms) |> result.try(speaking(host, _))
}

/// The target's installed extension owns the path and its reply shape.
pub fn post_extension(
  relay: Relay,
  path: String,
  body: String,
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  use answer <- result.try(relay.send(
    "POST",
    path,
    "application/json",
    bit_array.from_string(body),
    call_ms,
  ))
  use bytes <- result.try(success(answer))
  decode_reply(bytes, decoder)
}

/// The relay protocol carries JSON replies without HTTP headers. Check the
/// declared status and media, then let the caller's decoder handle older
/// peers that omit fields such as retry or takes_unfit.
pub fn answered(
  op: ops.Operation,
  answer: #(Int, BitArray),
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  use bytes <- result.try(success(answer))
  use _ <- result.try(
    ops.response_for(op, answer.0)
    |> result.try(fn(spec) { ops.media_for(spec.content, "application/json") })
    |> result.replace_error(Flaky("unexpected response to " <> op.id)),
  )
  decode_reply(bytes, decoder)
}

fn decode_reply(
  bytes: BitArray,
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  http.json_value(http.Body("application/json", bytes), decoder)
  |> result.replace_error(Flaky("the target answered badly"))
}

fn success(answer: #(Int, BitArray)) -> Result(BitArray, Trouble) {
  let #(status, bytes) = answer
  case status >= 200 && status < 300 {
    True -> Ok(bytes)
    False -> {
      let refusal = refusal_of(answer)
      case status >= 500 {
        True -> Error(Flaky("the target failed: " <> refusal.detail))
        False -> Error(Refused(refusal))
      }
    }
  }
}

/// The refusal an answer that is not 2xx carries: its code and detail, or
/// `target_error` and the body when it carries none.
fn refusal_of(answer: #(Int, BitArray)) -> Refusal {
  let text = bit_array.to_string(answer.1) |> result.unwrap("")
  let problem = {
    use code <- decode.optional_field("code", "target_error", decode.string)
    use detail <- decode.optional_field("detail", text, decode.string)
    decode.success(Refusal(code, detail))
  }
  json.parse(text, problem) |> result.unwrap(Refusal("target_error", text))
}

/// A target's refusal at staging, keeping its words. A table version or a
/// column it lacks is `transfer_target_older`: moves go only from an older
/// daemon to a newer one (robot-docs/workspaces.md). A missing extension or
/// table stays `transfer_unsupported`: a daemon from before
/// `transfer_extension_unavailable` answers it for an extension that failed
/// to load there too.
pub fn staged(refusal: Refusal) -> Refusal {
  case refusal.code {
    "transfer_version" -> Refusal("transfer_target_older", refusal.detail)
    _ -> refusal
  }
}

/// A target's answer to `POST /transfers/check`, keeping its words. That
/// route names an extension that failed to load there
/// (`transfer_extension_unavailable`), so a missing extension, table, column
/// or version is `transfer_target_older`.
pub fn checked(refusal: Refusal) -> Refusal {
  case refusal.code {
    "transfer_version" | "transfer_unsupported" ->
      Refusal("transfer_target_older", refusal.detail)
    _ -> refusal
  }
}

/// The transfer protocol the target's daemon speaks; 0 for a daemon from
/// before moves, which has no such route. Forwarding checks it as it
/// reaches a daemon; a move reads it from each answer (`speaking`).
fn target_protocol(relay: Relay, timeout_ms: Int) -> Result(Int, Trouble) {
  let op = ops.op_get_transfer_protocol
  use answer <- result.try(call(relay, op, [], http.Empty, timeout_ms))
  case answer.0 {
    404 -> Ok(0)
    _ ->
      answered(op, answer, decode.field("protocol", decode.int, decode.success))
  }
}

/// Refuses a target whose protocol is not this daemon's, naming both and
/// which side to update.
fn compatible(host: String, theirs: Int) -> Result(Nil, Refusal) {
  let ours = transfer.protocol
  let refuse = fn(side) {
    Error(Refusal(
      "transfer_protocol",
      host
        <> " runs transfer protocol "
        <> int.to_string(theirs)
        <> ", this daemon "
        <> int.to_string(ours)
        <> "; update albedo on "
        <> side,
    ))
  }
  case int.compare(theirs, ours) {
    order.Eq -> Ok(Nil)
    order.Lt -> refuse(host)
    order.Gt -> refuse("this machine")
  }
}

/// An answer from a target's transfer routes, refused as `transfer_protocol`
/// when the target speaks another protocol. Each answer from a daemon of
/// protocol 3 on names its protocol, so one that names none, success or
/// refusal, is from an older daemon. A 5xx and a 413, which the daemon's
/// listener may answer before any route, are left to the caller.
fn speaking(
  host: String,
  answer: #(Int, BitArray),
) -> Result(#(Int, BitArray), Trouble) {
  let #(status, bytes) = answer
  let theirs =
    bit_array.to_string(bytes)
    |> result.try(fn(text) {
      json.parse(
        text,
        decode.optional_field(
          "protocol",
          None,
          decode.optional(decode.int),
          decode.success,
        ),
      )
      |> result.replace_error(Nil)
    })
    |> result.unwrap(None)
  case status >= 500 || status == 413, theirs {
    True, _ -> Ok(answer)
    False, None -> Error(Refused(older(host)))
    False, Some(theirs) ->
      compatible(host, theirs)
      |> result.replace(answer)
      |> result.map_error(Refused)
  }
}

/// The refusal of a target whose daemon is from before this protocol.
fn older(host: String) -> Refusal {
  Refusal(
    "transfer_protocol",
    host
      <> " runs a transfer protocol older than this daemon's "
      <> int.to_string(transfer.protocol)
      <> "; update albedo on "
      <> host,
  )
}

const backoff_limit_ms = 30_000

/// The wait before retry `attempt` (from 0): 1 s doubling to 30 s.
pub fn backoff(attempt: Int) -> Int {
  int.min(
    backoff_limit_ms,
    1000 * int.bitwise_shift_left(1, int.min(attempt, 5)),
  )
}

/// One call: the header and body out, the answer's header and body back.
fn relay_call(
  port: Port,
  header: BitArray,
  body: BitArray,
  timeout_ms: Int,
) -> Result(#(BitArray, BitArray), String) {
  let sent =
    albedo_ports.send(port, bytes_tree.from_bit_array(header))
    |> result.try(fn(_) {
      albedo_ports.send(port, bytes_tree.from_bit_array(body))
    })
  case sent {
    Error(_) -> Error("the connection to the target is closed")
    Ok(Nil) -> {
      let deadline = albedo_clock.monotonic_ms() + timeout_ms
      let answer = {
        use answer <- result.try(frame(port, deadline))
        use bytes <- result.map(frame(port, deadline))
        #(answer, bytes)
      }
      case answer {
        Ok(_) -> answer
        Error(_) -> {
          close_port(port)
          answer
        }
      }
    }
  }
}

/// Closes the relay's port and drops what it already sent, its exit status
/// included, so none of it stays in the caller's mailbox.
pub fn close(relay: Relay) -> Nil {
  relay.close()
}

fn close_port(port: Port) -> Nil {
  albedo_ports.close(port)
  flush(port)
}

fn flush(port: Port) -> Nil {
  case albedo_ports.next(port, 0) {
    Ok(_) -> flush(port)
    Error(Nil) -> Nil
  }
}

fn frame(port: Port, deadline: Int) -> Result(BitArray, String) {
  case albedo_ports.next(port, albedo_ports.remaining(deadline)) {
    Ok(albedo_ports.Data(data)) -> Ok(data)
    Ok(albedo_ports.Exited(status)) ->
      Error("relay " <> albedo_ports.describe_exit(status))
    Ok(_) -> frame(port, deadline)
    Error(Nil) -> Error("the target stopped answering")
  }
}
