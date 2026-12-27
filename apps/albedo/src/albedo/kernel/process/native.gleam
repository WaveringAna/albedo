//// Typed bindings the kernel's owners share: the ports of the bridge,
//// launcher, spare, zygote, and signal helper programs, the unix sockets of
//// local kernels and the zygote, and the few OTP calls (logging, labels,
//// registered names, run directories) that have no Gleam library. Each
//// binding is the OTP call itself. A call that raises on a closed port or
//// socket returns a value instead, so a dead peer never crashes its owner.

import albedo/platform/host/process_name as python_name
import albedo_bytes/term
import albedo_bytes/term_codec
import albedo_env
import albedo_env/log as env_log
import albedo_process
import albedo_protect
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Selector}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// An `open_port` setting, spelled as the Erlang term it encodes.
pub type Setting {
  Binary
  Eof
  ExitStatus
  UseStdio
  Hide
  Packet(Int)
  Line(Int)
  Args(List(String))
  Cd(String)
  Env(List(#(Charlist, Dynamic)))
}

type PortName {
  SpawnExecutable(String)
}

/// Starts `executable`. The error is the exception `open_port` raised.
pub fn open(
  executable: String,
  settings: List(Setting),
) -> Result(Port, String) {
  albedo_protect.attempt(fn() {
    open_port(SpawnExecutable(executable), settings)
  })
}

/// Writes to a port. A closed port drops the data.
pub fn command(port: Port, data: BytesTree) -> Nil {
  let _sent = albedo_protect.attempt(fn() { port_command(port, data) })
  Nil
}

/// Closes a port. Closing one already closed is not an error.
pub fn close(port: Port) -> Nil {
  let _closed = albedo_protect.attempt(fn() { port_close(port) })
  Nil
}

/// The OS pid of a port's program while the port is open.
pub fn os_pid(port: Port) -> Option(Int) {
  case decode.run(port_info(port, OsPid), decode.at([1], decode.int)) {
    Ok(pid) if pid > 1 -> Some(pid)
    _ -> None
  }
}

/// Whether the port is still open.
pub fn is_open(port: Port) -> Bool {
  port_info(port, Id) != atom.to_dynamic(atom.create("undefined"))
}

/// What a port, or a process that speaks as one, sends its owner.
pub type Event {
  /// A packet, or a chunk of output.
  Data(BitArray)
  /// A whole line, with `line` mode.
  Eol(BitArray)
  /// A line longer than the `line` setting allows, in parts.
  NoEol(BitArray)
  /// The program closed its output, with `eof` mode.
  Closed
  /// The program exited, with `exit_status`.
  Exited(Int)
  /// Anything else the port's peer sent under the port's identity.
  Other(Dynamic)
}

/// Selects the `{Owner, Event}` messages of one port, or of one process
/// that speaks as a port (`peer` is then its pid).
pub fn select(
  selector: Selector(message),
  peer: Dynamic,
  mapping: fn(Event) -> message,
) -> Selector(message) {
  process.select_record(selector, tag: peer, fields: 1, mapping: fn(message) {
    mapping(event(message))
  })
}

fn event(message: Dynamic) -> Event {
  let payload = term_codec.tuple(message) |> result.unwrap([])
  case payload {
    [_, body] -> body_event(body)
    _ -> Other(message)
  }
}

fn body_event(body: Dynamic) -> Event {
  case term_codec.tuple(body) {
    Ok([tag, value]) ->
      case atom_name(tag) {
        "data" ->
          case term_codec.binary(value) {
            Ok(bytes) -> Data(bytes)
            Error(Nil) -> line(value, body)
          }
        "exit_status" ->
          decode.run(value, decode.int)
          |> result.map(Exited)
          |> result.unwrap(Other(body))
        _ -> Other(body)
      }
    _ ->
      case atom_name(body) {
        "eof" -> Closed
        _ -> Other(body)
      }
  }
}

fn line(value: Dynamic, body: Dynamic) -> Event {
  case term_codec.tuple(value) {
    Ok([kind, bytes]) ->
      case atom_name(kind), term_codec.binary(bytes) {
        "eol", Ok(bytes) -> Eol(bytes)
        "noeol", Ok(bytes) -> NoEol(bytes)
        _, _ -> Other(body)
      }
    _ -> Other(body)
  }
}

fn atom_name(value: Dynamic) -> String {
  case decode.run(value, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> ""
  }
}

/// A connected local stream socket in active mode.
pub type Socket

/// A `gen_tcp:connect` option.
pub type SocketOption {
  Local
  SocketBinary
  /// `{packet, 4}`.
  Framed
  /// `{packet, line}`.
  Lines
  Active(Bool)
  Buffer(Int)
}

/// Connects to the unix socket at `path`. The error names why, as
/// `gen_tcp` does (`enoent`, `econnrefused`, ...).
pub fn connect(
  path: String,
  options: List(SocketOption),
  timeout: Option(Int),
) -> Result(Socket, String) {
  let address = #(atom.create("local"), path)
  let options = list_options(options)
  let connected =
    albedo_protect.attempt(fn() {
      case timeout {
        Some(ms) -> gen_tcp_connect_within(address, 0, options, ms)
        None -> gen_tcp_connect(address, 0, options)
      }
    })
  case connected {
    Ok(Ok(socket)) -> Ok(socket)
    Ok(Error(reason)) -> Error(term_text(reason))
    Error(reason) -> Error(reason)
  }
}

fn list_options(options: List(SocketOption)) -> List(Dynamic) {
  let packet = fn(kind) { term.to_dynamic(#(atom.create("packet"), kind)) }
  list.map(options, fn(option) {
    case option {
      Local -> atom.to_dynamic(atom.create("local"))
      SocketBinary -> atom.to_dynamic(atom.create("binary"))
      Framed -> packet(dynamic.int(4))
      Lines -> packet(atom.to_dynamic(atom.create("line")))
      Active(on) -> term.to_dynamic(#(atom.create("active"), dynamic.bool(on)))
      Buffer(bytes) ->
        term.to_dynamic(#(atom.create("buffer"), dynamic.int(bytes)))
    }
  })
}

/// Writes to a socket. A closed socket drops the data.
pub fn send(socket: Socket, data: BytesTree) -> Nil {
  let _sent = albedo_protect.attempt(fn() { gen_tcp_send(socket, data) })
  Nil
}

pub fn close_socket(socket: Socket) -> Nil {
  let _closed = albedo_protect.attempt(fn() { gen_tcp_close(socket) })
  Nil
}

/// What an active socket sends its owner.
pub type SocketEvent {
  Received(BitArray)
  /// The peer closed the connection, or it failed.
  Hangup
  /// A message of another socket.
  Elsewhere
}

/// Selects one socket's `tcp`, `tcp_closed`, and `tcp_error` messages. The
/// owner must hold no other active socket: another's messages are taken too,
/// as `Elsewhere`.
pub fn select_socket(
  selector: Selector(message),
  socket: Socket,
  mapping: fn(SocketEvent) -> message,
) -> Selector(message) {
  let ours = fn(message: Dynamic) {
    case term_codec.tuple(message) {
      Ok([_, from, ..]) -> from == socket_to_dynamic(socket)
      _ -> False
    }
  }
  selector
  |> process.select_record(
    tag: atom.create("tcp"),
    fields: 2,
    mapping: fn(message) {
      case ours(message), term_codec.tuple(message) {
        True, Ok([_, _, data]) ->
          case term_codec.binary(data) {
            Ok(bytes) -> mapping(Received(bytes))
            Error(Nil) -> mapping(Elsewhere)
          }
        _, _ -> mapping(Elsewhere)
      }
    },
  )
  |> process.select_record(
    tag: atom.create("tcp_closed"),
    fields: 1,
    mapping: fn(message) {
      case ours(message) {
        True -> mapping(Hangup)
        False -> mapping(Elsewhere)
      }
    },
  )
  |> process.select_record(
    tag: atom.create("tcp_error"),
    fields: 2,
    mapping: fn(message) {
      case ours(message) {
        True -> mapping(Hangup)
        False -> mapping(Elsewhere)
      }
    },
  )
}

/// The `{'EXIT', From, Reason}` a trapping owner gets when `from` ends:
/// `True` for that peer, `False` for any other mail.
pub fn exit_of(message: Dynamic, from: Dynamic) -> Bool {
  case term_codec.tuple(message) {
    Ok([tag, sender, _]) ->
      tag == atom.to_dynamic(atom.create("EXIT")) && sender == from
    _ -> False
  }
}

pub fn port_to_dynamic(port: Port) -> Dynamic {
  term.to_dynamic(port)
}

pub fn socket_to_dynamic(socket: Socket) -> Dynamic {
  term.to_dynamic(socket)
}

/// A term as `~p` prints it, for error text.
pub fn term_text(term: Dynamic) -> String {
  albedo_protect.describe(term)
}

type PortInfoItem {
  OsPid
  Id
}

@external(erlang, "erlang", "open_port")
fn open_port(name: PortName, settings: List(Setting)) -> Port

@external(erlang, "erlang", "port_command")
fn port_command(port: Port, data: BytesTree) -> Bool

@external(erlang, "erlang", "port_close")
fn port_close(port: Port) -> Bool

@external(erlang, "erlang", "port_info")
fn port_info(port: Port, item: PortInfoItem) -> Dynamic

@external(erlang, "gen_tcp", "connect")
fn gen_tcp_connect(
  address: #(Atom, String),
  port: Int,
  options: List(Dynamic),
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "connect")
fn gen_tcp_connect_within(
  address: #(Atom, String),
  port: Int,
  options: List(Dynamic),
  timeout: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, data: BytesTree) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic

/// Logs an owner event to the daemon log, as `albedo_python: Event` printed
/// like an Erlang term. The log is pinned to this node's user: a process
/// started for a remote caller, such as an inspection probe, has that node's
/// group leader, and logger would print the event there instead.
pub fn log(event: a) -> Nil {
  let _logged =
    albedo_protect.attempt(fn() {
      let message = "albedo_python: " <> term_text(term.to_dynamic(event))
      let leader =
        option.unwrap(whereis_pid(atom.create("user")), process.self())
      env_log.error_with_group_leader(message, leader)
    })
  Nil
}

/// The python executable under the alias that names its role.
pub fn python(python: String, role: String) -> String {
  process_name(python, charlist.from_string(role))
}

fn process_name(python: String, role: Charlist) -> String {
  python_name.python(python, charlist.to_string(role))
}

/// The registered process, when there is one.
pub fn whereis_pid(name: Atom) -> Option(Pid) {
  case albedo_process.decode_pid(whereis(name)) {
    Ok(pid) -> Some(pid)
    Error(Nil) -> None
  }
}

/// Registers `pid` under `name`. An error when the name is taken.
pub fn register(name: Atom, pid: Pid) -> Result(Nil, Nil) {
  case albedo_protect.attempt(fn() { erlang_register(name, pid) }) {
    Ok(True) -> Ok(Nil)
    _ -> Error(Nil)
  }
}

/// Reduces the calling process's memory until its next message.
@external(erlang, "erlang", "hibernate")
pub fn hibernate() -> Dynamic

@external(erlang, "erlang", "whereis")
fn whereis(name: Atom) -> Dynamic

@external(erlang, "erlang", "register")
fn erlang_register(name: Atom, pid: Pid) -> Bool

/// A positive integer unique in this node.
pub fn unique() -> Int {
  albedo_process.unique_positive_integer()
}

/// This VM's OS pid.
pub fn os_getpid() -> String {
  albedo_env.os_pid()
}
