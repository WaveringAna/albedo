//// A standby: a started VM with its dependency apps and code loaded, waiting
//// for a CLI to hand it a home. It holds nothing that depends on HOME or
//// ALBEDO_HOME, opens no storage, binds no port and writes no daemon.json.
//// After the handover `wait` returns and the caller runs the ordinary daemon
//// main.
////
//// standby.gleam owns the checks, the record, the code load, the environment
//// merge and the flush marks. This module keeps the sequence of steps and
//// what it is bound to: the unix socket handover, whose request carries a
//// descriptor in SCM_RIGHTS, the descriptor ports and the registered relay
//// process they are connected to, and the halts.

import albedo/lifecycle/standby
import albedo_bytes/term
import albedo_env
import albedo_file
import albedo_ports
import albedo_process
import albedo_process/pinned
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const handover_ms = 5000

const token_bytes = 32

/// Where this standby advertises itself, listens and logs before the
/// handover.
type Paths {
  Paths(record: String, socket: String, log: String)
}

/// Returns at once unless `ALBEDO_STANDBY_SERVE` names a standby directory;
/// then returns only after a handover, with the CLI's environment applied.
pub fn wait() -> Nil {
  case albedo_env.lookup("ALBEDO_STANDBY_SERVE") {
    None -> Nil
    Some(base) -> serve(base)
  }
}

fn serve(base: String) -> Nil {
  let digest = case standby.sealed_digest() {
    Ok(sealed) -> sealed
    Error(Nil) -> halt(0)
  }
  let pid = albedo_env.os_pid()
  // The digest is hex, so its first 16 bytes are its first 16 characters.
  let key = binary_part(digest, 0, 16)
  let paths =
    Paths(
      record: albedo_file.join(base, key <> ".json"),
      socket: albedo_file.join(base, key <> "-" <> pid <> ".sock"),
      log: albedo_file.join(base, key <> "-" <> pid <> ".log"),
    )
  let log = case open_log(paths.log, [Append, Raw, Binary]) {
    Ok(log) -> log
    Error(_) -> leave(paths)
  }
  relay(log)
  let started = albedo_env.all()
  let launched = launch_environment(paths)
  let watcher = watch_parent(paths, albedo_env.lookup("ALBEDO_PARENT_PID"))
  case standby.owned(base, paths.log) {
    True -> Nil
    False -> leave(paths)
  }
  case standby.live_record(paths.record) {
    True -> leave(paths)
    False -> Nil
  }
  // Advertised before loading, so a CLI arriving meanwhile starts no other;
  // it finds no socket yet and boots cold.
  case standby.write_record(paths.record, paths.socket, digest, pid) {
    Ok(Nil) -> Nil
    Error(Nil) -> leave(paths)
  }
  standby.load_code()
  list.each(processes(), garbage_collect)
  let listener = case listen(paths.socket) {
    Ok(listener) -> listener
    Error(Nil) -> leave(paths)
  }
  case socket_accept(listener, standby.idle_ms()) {
    Ok(connection) -> {
      let _closed = socket_close(listener)
      forget(paths)
      handover(connection, digest, started, launched, watcher, log, paths)
    }
    Error(_) -> leave(paths)
  }
}

/// The environment the CLI started this standby with, before the launcher
/// scripts changed it.
fn launch_environment(paths: Paths) -> Dynamic {
  case albedo_env.lookup("ALBEDO_STANDBY_ENV") {
    None -> leave(paths)
    Some(encoded) ->
      case json.parse(encoded, decode.dynamic) {
        Ok(launched) -> launched
        Error(_) -> leave(paths)
      }
  }
}

fn listen(path: String) -> Result(Socket, Nil) {
  let _deleted = delete_file(path)
  use socket <- result.try(
    socket_open(Local, Stream, Default) |> result.replace_error(Nil),
  )
  let address =
    dict.from_list([
      #(atom.create("family"), term.to_dynamic(Local)),
      #(atom.create("path"), term.to_dynamic(path)),
    ])
  case
    socket_bind(socket, address) == ok() && socket_listen(socket, 4) == ok()
  {
    True -> Ok(socket)
    False -> {
      let _closed = socket_close(socket)
      Error(Nil)
    }
  }
}

/// The socket and the record go once a CLI connects, so no second CLI can
/// take this standby; the record stays when a newer standby replaced it.
fn forget(paths: Paths) -> Nil {
  let _deleted_socket = delete_file(paths.socket)
  let own = int.parse(albedo_env.os_pid())
  case standby.record_pid(paths.record) == own {
    True -> {
      let _deleted_record = delete_file(paths.record)
      Nil
    }
    False -> Nil
  }
}

fn leave(paths: Paths) -> a {
  forget(paths)
  let _deleted_log = delete_file(paths.log)
  halt(0)
}

/// The CLI sends a 4-byte length, a JSON request and its log descriptor.
/// The standby answers `ok` or `refuse <why>`, and starts only after `go`.
fn handover(
  connection: Socket,
  digest: String,
  started: List(#(String, String)),
  launched: Dynamic,
  watcher: Watcher,
  log: Dynamic,
  paths: Paths,
) -> Nil {
  case receive_request(connection) {
    Error(Nil) -> leave(paths)
    Ok(#(request, fd)) ->
      case standby.environment(request, digest, started, launched) {
        Ok(#(environment, cwd)) -> {
          stop_watching(watcher)
          confirm_handover(connection, environment, cwd, fd, log, paths)
        }
        Error(why) -> {
          let _sent = socket_send(connection, <<"refuse ", why:utf8, "\n">>)
          leave(paths)
        }
      }
  }
}

fn confirm_handover(
  connection: Socket,
  environment: List(#(String, String)),
  cwd: String,
  fd: Int,
  log: Dynamic,
  paths: Paths,
) -> Nil {
  case socket_send(connection, <<"ok\n">>) == ok() {
    False -> leave(paths)
    True ->
      case socket_recv(connection, 3, handover_ms) {
        Ok(<<"go\n">>) -> start(connection, environment, cwd, fd, log, paths)
        _ -> leave(paths)
      }
  }
}

fn receive_request(connection: Socket) -> Result(#(Dynamic, Int), Nil) {
  let message = {
    use iov <- decode.field(atom.create("iov"), decode.list(decode.bit_array))
    use ctrl <- decode.field(
      atom.create("ctrl"),
      decode.list(control_descriptor()),
    )
    case ctrl {
      [fd] -> decode.success(#(bit_array.concat(iov), fd))
      _ -> decode.failure(#(<<>>, 0), "one descriptor")
    }
  }
  use received <- result.try(
    socket_recvmsg(connection, 0, 0, [], handover_ms)
    |> result.replace_error(Nil),
  )
  use #(head, fd) <- result.try(
    decode.run(received, message) |> result.replace_error(Nil),
  )
  use body <- result.try(rest(connection, head))
  use request <- result.map(
    json.parse_bits(body, decode.dynamic) |> result.replace_error(Nil),
  )
  #(request, fd)
}

/// The descriptor an SCM_RIGHTS control message carries.
fn control_descriptor() -> decode.Decoder(Int) {
  use level <- decode.field(atom.create("level"), atom.decoder())
  use kind <- decode.field(atom.create("type"), atom.decoder())
  use data <- decode.field(atom.create("data"), decode.bit_array)
  case atom.to_string(level), atom.to_string(kind), data {
    "socket", "rights", <<fd:32-native, _:bits>> -> decode.success(fd)
    _, _, _ -> decode.failure(0, "descriptor")
  }
}

/// The request body once its 4-byte length has arrived in full.
fn rest(connection: Socket, partial: BitArray) -> Result(BitArray, Nil) {
  case partial {
    <<length:32, body:bytes-size(length)>> -> Ok(body)
    _ ->
      case socket_recv(connection, 0, handover_ms) {
        Ok(more) -> rest(connection, <<partial:bits, more:bits>>)
        Error(_) -> Error(Nil)
      }
  }
}

fn start(
  connection: Socket,
  environment: List(#(String, String)),
  cwd: String,
  fd: Int,
  log: Dynamic,
  paths: Paths,
) -> Nil {
  let wanted = dict.from_list(environment)
  list.each(albedo_env.all(), fn(entry) {
    let #(name, _) = entry
    case dict.has_key(wanted, name) {
      True -> Nil
      False -> {
        albedo_env.unset(name)
      }
    }
  })
  list.each(environment, fn(entry) { albedo_env.set(entry.0, entry.1) })
  let _cwd = set_cwd(cwd)
  let sink = open_descriptor(Fd(fd, fd), [Out, Binary])
  relay_to(sink)
  let _closed_log = close_file(log)
  let _deleted_log = delete_file(paths.log)
  let holder = process.spawn_unlinked(fn() { hold(connection) })
  case socket_setopt(connection, #(Otp, ControllingProcess), holder) == ok() {
    True -> Nil
    False -> leave(paths)
  }
  pinned.put(handover_connection(), "connection", connection)
}

/// The CLI closes its end once the daemon is ready.
fn hold(connection: Socket) -> Nil {
  let _received = socket_recv_forever(connection, 0, Infinity)
  pinned.erase(handover_connection(), "connection")
  let _closed = socket_close(connection)
  Nil
}

/// Tells a CLI still waiting on the handover why the daemon is about to
/// halt, which it cannot learn from a process it did not start.
pub fn exiting(status: Int) -> Nil {
  case pinned.get(handover_connection(), "connection") {
    Ok(connection) -> {
      let message = "exit " <> int.to_string(status) <> "\n"
      let _sent = socket_send(connection, bit_array.from_string(message))
      Nil
    }
    Error(Nil) -> Nil
  }
}

fn handover_connection() -> pinned.Pinned(Socket) {
  pinned.new("albedo/lifecycle/standby_handover")
}

// ---- the parent watcher ---------------------------------------------------

/// A test runner's standby ends with the runner. The daemon a handover starts
/// watches the parent of the CLI that handed it over instead.
type Watcher {
  Unwatched
  Watching(pid: Pid, stop: Subject(Subject(Nil)))
}

fn watch_parent(paths: Paths, parent: option.Option(String)) -> Watcher {
  case option.map(parent, int.parse) {
    Some(Ok(pid)) if pid > 0 -> {
      let started = process.new_subject()
      let watcher =
        process.spawn_unlinked(fn() {
          let stop = process.new_subject()
          process.send(started, stop)
          watch(paths, pid, stop)
        })
      case process.receive(started, handover_ms) {
        Ok(stop) -> Watching(watcher, stop)
        Error(Nil) -> leave(paths)
      }
    }
    _ -> Unwatched
  }
}

type WatchEvent {
  ParentGone
  StopWatching(reply: Subject(Nil))
}

fn watch(paths: Paths, pid: Int, stop: Subject(Subject(Nil))) -> Nil {
  let script =
    "while kill -0 "
    <> int.to_string(pid)
    <> " 2>/dev/null && kill -0 $PPID 2>/dev/null; do sleep 1; done"
  let port =
    albedo_ports.open("/bin/sh", [
      albedo_ports.Args(["-c", script]),
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let events =
    process.new_selector()
    |> albedo_ports.select(port, fn(event) {
      case event {
        albedo_ports.Exited(_) -> Some(ParentGone)
        _ -> None
      }
    })
    |> process.select_map(stop, fn(reply) { Some(StopWatching(reply)) })
  watch_loop(paths, port, events)
}

fn watch_loop(
  paths: Paths,
  port: Port,
  events: process.Selector(option.Option(WatchEvent)),
) -> Nil {
  case process.selector_receive_forever(events) {
    Some(ParentGone) -> leave(paths)
    Some(StopWatching(reply)) -> {
      case albedo_ports.os_pid(port) {
        Ok(shell) -> {
          let _killed =
            albedo_ports.open("/bin/sh", [
              albedo_ports.Args(["-c", "kill " <> int.to_string(shell)]),
              albedo_ports.Hide,
            ])
          Nil
        }
        Error(Nil) -> Nil
      }
      process.send(reply, Nil)
    }
    None -> watch_loop(paths, port, events)
  }
}

fn stop_watching(watcher: Watcher) -> Nil {
  case watcher {
    Unwatched -> Nil
    Watching(pid, stop) -> {
      let monitor = process.monitor(pid)
      let reply = process.new_subject()
      process.send(stop, reply)
      let _stopped =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
    }
  }
}

// ---- the output relay -----------------------------------------------------

/// Where the relay writes: the standby's own log before the handover, the
/// CLI's daemon.log after it.
type Sink {
  FileSink(Dynamic)
  PortSink(Port)
}

type RelayMessage {
  SetSink(Port, reply: Subject(Nil))
  WaitFlush(token: BitArray, reply: Subject(Nil))
}

type RelayEvent {
  Output(BitArray)
  InputEnded
  Relay(RelayMessage)
  Ignored
}

/// The relay's registered name, `albedo_standby_relay`.
fn relay_name() -> process.Name(RelayMessage) {
  albedo_process.static_name(atom.create("albedo_standby_relay"))
}

/// The VM's stdout and stderr, and every port program's, are one pipe whose
/// read end the CLI gave the standby as fd 3. Before the handover the relay
/// copies it to the standby's own log; after it, to the CLI's daemon.log.
fn relay(log: Dynamic) -> Nil {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    case process.register(process.self(), relay_name()) {
      Error(Nil) -> process.send(ready, Error(Nil))
      Ok(Nil) -> {
        let input = open_descriptor(Fd(3, 3), [In, Binary, Eof])
        process.send(ready, Ok(Nil))
        let events =
          process.new_selector()
          |> process.select_record(tag: input, fields: 1, mapping: relay_input)
          |> process.select_map(process.named_subject(relay_name()), Relay)
        relay_loop(events, FileSink(log), <<>>, dict.new())
      }
    }
  })
  case process.receive(ready, 5000) {
    Ok(Ok(Nil)) -> Nil
    _ -> halt(0)
  }
}

fn relay_input(message: Dynamic) -> RelayEvent {
  case decode.run(message, decode.at([1], decode.dynamic)) {
    Ok(payload) ->
      case decode.run(payload, decode.at([1], decode.bit_array)) {
        Ok(data) -> Output(data)
        Error(_) ->
          case payload == atom.to_dynamic(atom.create("eof")) {
            True -> InputEnded
            False -> Ignored
          }
      }
    Error(_) -> Ignored
  }
}

fn relay_to(sink: Port) -> Nil {
  case process.named(relay_name()) {
    Error(Nil) -> Nil
    Ok(relay) -> {
      let monitor = process.monitor(relay)
      let reply = process.new_subject()
      process.send(process.named_subject(relay_name()), SetSink(sink, reply))
      let _switched =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(5000)
      process.demonitor_process(monitor)
      let _connected = port_connect(sink, relay)
      let _unlinked = unlink(sink)
      Nil
    }
  }
}

fn relay_loop(
  events: process.Selector(RelayEvent),
  sink: Sink,
  held: BitArray,
  waiting: dict.Dict(BitArray, Subject(Nil)),
) -> Nil {
  case process.selector_receive_forever(events) {
    Output(data) -> {
      let #(held, waiting) = deliver(<<held:bits, data:bits>>, sink, waiting)
      relay_loop(events, sink, held, waiting)
    }
    InputEnded -> Nil
    Relay(SetSink(port, reply)) -> {
      process.send(reply, Nil)
      relay_loop(events, PortSink(port), held, waiting)
    }
    Relay(WaitFlush(token, reply)) ->
      relay_loop(events, sink, held, dict.insert(waiting, token, reply))
    Ignored -> relay_loop(events, sink, held, waiting)
  }
}

/// Writes everything up to a flush mark, answers the mark's waiter and goes
/// on after it. standby.gleam finds the marks and holds back a cut one.
fn deliver(
  data: BitArray,
  sink: Sink,
  waiting: dict.Dict(BitArray, Subject(Nil)),
) -> #(BitArray, dict.Dict(BitArray, Subject(Nil))) {
  let #(pieces, held) = standby.split_marks(data)
  let waiting =
    list.fold(pieces, waiting, fn(left, piece) {
      case piece {
        standby.Output(bytes) -> {
          write(sink, bytes)
          left
        }
        standby.Mark(token) ->
          case dict.get(left, token) {
            Ok(reply) -> {
              process.send(reply, Nil)
              dict.delete(left, token)
            }
            Error(Nil) -> left
          }
      }
    })
  #(held, waiting)
}

fn write(sink: Sink, bytes: BitArray) -> Nil {
  case sink {
    FileSink(log) -> {
      let _written = write_file(log, bytes)
      Nil
    }
    PortSink(port) -> {
      let _sent = port_command(port, bytes)
      Nil
    }
  }
}

/// Returns once everything the VM wrote to stdout or stderr before the call
/// has reached the log; the daemon calls it before it halts.
pub fn flush() -> Nil {
  case process.named(relay_name()) {
    Error(Nil) -> Nil
    Ok(_) -> {
      let token =
        strong_rand_bytes(token_bytes / 2)
        |> bit_array.base16_encode
        |> string.lowercase
        |> bit_array.from_string
      let reply = process.new_subject()
      process.send(process.named_subject(relay_name()), WaitFlush(token, reply))
      put_chars(StandardError, <<standby.mark():bits, token:bits, 0>>)
      let _flushed = process.receive(reply, 1000)
      Nil
    }
  }
}

// ---- bindings -------------------------------------------------------------

type Socket

type Domain {
  Local
}

type SocketType {
  Stream
}

type Protocol {
  Default
}

type OptionLevel {
  Otp
}

type OtpOption {
  ControllingProcess
}

type Timeout {
  Infinity
}

/// `{fd, In, Out}`.
type PortName {
  Fd(Int, Int)
}

/// `file:open` modes and descriptor port settings, as the atoms they are.
type Flag {
  Append
  Raw
  Binary
  In
  Out
  Eof
}

type Device {
  StandardError
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "socket", "open")
fn socket_open(
  domain: Domain,
  kind: SocketType,
  protocol: Protocol,
) -> Result(Socket, Dynamic)

@external(erlang, "socket", "bind")
fn socket_bind(socket: Socket, address: dict.Dict(Atom, Dynamic)) -> Dynamic

@external(erlang, "socket", "listen")
fn socket_listen(socket: Socket, backlog: Int) -> Dynamic

@external(erlang, "socket", "accept")
fn socket_accept(socket: Socket, timeout: Int) -> Result(Socket, Dynamic)

@external(erlang, "socket", "close")
fn socket_close(socket: Socket) -> Dynamic

@external(erlang, "socket", "send")
fn socket_send(socket: Socket, data: BitArray) -> Dynamic

@external(erlang, "socket", "recv")
fn socket_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "socket", "recv")
fn socket_recv_forever(
  socket: Socket,
  length: Int,
  timeout: Timeout,
) -> Result(BitArray, Dynamic)

@external(erlang, "socket", "recvmsg")
fn socket_recvmsg(
  socket: Socket,
  buffer_size: Int,
  control_size: Int,
  flags: List(Atom),
  timeout: Int,
) -> Result(Dynamic, Dynamic)

@external(erlang, "socket", "setopt")
fn socket_setopt(
  socket: Socket,
  option: #(OptionLevel, OtpOption),
  value: Pid,
) -> Dynamic

@external(erlang, "erlang", "open_port")
fn open_descriptor(name: PortName, settings: List(Flag)) -> Port

@external(erlang, "erlang", "port_command")
fn port_command(port: Port, data: BitArray) -> Bool

@external(erlang, "erlang", "port_connect")
fn port_connect(port: Port, pid: Pid) -> Bool

@external(erlang, "erlang", "unlink")
fn unlink(port: Port) -> Bool

@external(erlang, "file", "open")
fn open_log(path: String, modes: List(Flag)) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "write")
fn write_file(device: Dynamic, bytes: BitArray) -> Dynamic

@external(erlang, "file", "close")
fn close_file(device: Dynamic) -> Dynamic

fn delete_file(path: String) -> Nil {
  albedo_file.delete(path)
}

@external(erlang, "file", "set_cwd")
fn set_cwd(path: String) -> Dynamic

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "erlang", "processes")
fn processes() -> List(Pid)

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect(pid: Pid) -> Bool

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> a

@external(erlang, "crypto", "strong_rand_bytes")
fn strong_rand_bytes(count: Int) -> BitArray

@external(erlang, "io", "put_chars")
fn put_chars(device: Device, data: BitArray) -> Atom
