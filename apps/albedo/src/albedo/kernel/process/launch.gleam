//// Fresh local launches: the policy that picks a spare, the zygote, or a cold
//// start, the cold launcher itself, and the relay that owns a local kernel's
//// socket. Adoption is reported only after the kernel socket accepts a
//// connection, and the spare's owner retains checked process cleanup.

import albedo/kernel/process/native
import albedo/platform/host/environment
import albedo_bytes/term
import albedo_clock
import albedo_env
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

/// Missing means cleanup confirmed loss or the custodian has already stopped.
/// Unconfirmed must fail the open instead of starting a second kernel.
pub type Adoption {
  Ready
  Missing
  Unconfirmed
}

/// A spare is single use. A fallback tree must bypass the current-tree zygote,
/// while an explicitly reserved spare still takes the adoption path.
pub fn start(
  fallback: Bool,
  spare: Option(spare),
  fork: fn() -> Adoption,
  adopt: fn(spare) -> Adoption,
  cold: fn() -> Int,
) -> Int {
  case spare {
    Some(spare) ->
      case adopt(spare) {
        Ready -> 0
        Missing -> cold()
        Unconfirmed -> 3
      }
    None if fallback -> cold()
    None ->
      case fork() {
        Ready -> 0
        Missing -> cold()
        Unconfirmed -> 3
      }
  }
}

/// Whether spares fork from the daemon's zygote (`albedo_zygote.py`): on
/// Linux unless `ALBEDO_KERNEL_ZYGOTE=0`, elsewhere only with `=1`. On
/// macOS, 16 KB pages leave a fork only about 4 MB smaller than a cold kernel
/// after a few cells, and a thread ever started in the zygote can crash it.
pub fn zygote_enabled() -> Bool {
  case albedo_env.lookup("ALBEDO_KERNEL_ZYGOTE") {
    Some("0") -> False
    Some("1") -> True
    _ -> albedo_env.os_type() == albedo_env.Unix("linux")
  }
}

/// What a spare's first line says.
pub type Readiness {
  /// Imports are done. The line names the bundle and the spare's pid,
  /// above 1, and is the spare's checked identity.
  Imported(fields: Dynamic)
  /// A zygote whose bundle changed refuses the fork and exits.
  Stale
  Invalid
}

pub fn readiness(line: BitArray) -> Readiness {
  let imported = {
    use _ <- decode.field("ready", decode.string)
    use pid <- decode.field("pid", decode.int)
    use fields <- decode.then(decode.dynamic)
    case pid > 1 {
      True -> decode.success(Imported(fields))
      False -> decode.failure(Invalid, "pid")
    }
  }
  let stale =
    decode.field("stale", decode.dynamic, fn(_) { decode.success(Stale) })
  json.parse_bits(line, decode.one_of(imported, [stale]))
  |> result.unwrap(Invalid)
}

/// What a cold launch runs: the interpreter, its arguments, its folder, and
/// the token it reads as its one line of stdin.
pub type Cold {
  Cold(python: String, args: List(String), cwd: String, token: String)
}

/// Starts the kernel itself. The kernel closes its stdout once it listens
/// (or exits), and 0 then means "try the socket". A program that cannot
/// start is 1. The port has no `exit_status`: with it, erts holds the eof
/// until the kernel exits.
pub fn cold(launch: Cold) -> Int {
  let opened =
    native.open(native.python(launch.python, "kernel"), [
      native.Binary,
      native.Eof,
      native.UseStdio,
      native.Hide,
      native.Args(launch.args),
      native.Cd(launch.cwd),
      native.Env(environment.clean()),
    ])
  case opened {
    Error(_) -> 1
    Ok(port) -> {
      native.command(port, bytes_tree.from_string(launch.token <> "\n"))
      launched(port)
    }
  }
}

fn launched(port: Port) -> Int {
  let selector =
    process.new_selector()
    |> native.select(native.port_to_dynamic(port), fn(event) { event })
  case process.selector_receive_forever(selector) {
    native.Closed -> {
      native.close(port)
      0
    }
    _ -> launched(port)
  }
}

/// What a relay sends its owner, as a bridge port would:
/// `{Relay, {data, Frame}}` and `{Relay, {exit_status, Status}}`.
pub type Relayed {
  Data(BitArray)
  ExitStatus(Int)
}

/// What the owner sends its relay: `{Owner, {command, Frame}}` and
/// `{Owner, close}`.
pub type Command {
  Command(BytesTree)
  Close
}

/// The relay's exit status when no kernel is at the socket.
const gone = 3

/// The subject a relay's owner writes to.
pub fn commands(relay: Pid, owner: Pid) -> Subject(Command) {
  process.unsafely_create_subject(relay, term.to_dynamic(owner))
}

/// Owns a local kernel's socket for `owner` and speaks as a bridge port
/// would. `start` launches the kernel when there is one to start and
/// returns the launcher's status. The relay connects once it is 0.
pub fn relay(owner: Pid, socket: String, start: fn() -> Int) -> Nil {
  let watch = process.monitor(owner)
  let to_owner =
    process.unsafely_create_subject(owner, term.to_dynamic(process.self()))
  case start() {
    0 ->
      case
        native.connect(
          socket,
          [
            native.Local,
            native.SocketBinary,
            native.Framed,
            native.Active(True),
          ],
          None,
        )
      {
        Ok(connection) -> relay_loop(owner, watch, to_owner, connection)
        Error("enoent") | Error("econnrefused") | Error("enotdir") ->
          process.send(to_owner, ExitStatus(gone))
        Error(_) -> process.send(to_owner, ExitStatus(1))
      }
    status -> process.send(to_owner, ExitStatus(status))
  }
}

type Relaying {
  FromKernel(native.SocketEvent)
  FromOwner(Command)
  OwnerDown
}

fn relay_loop(
  owner: Pid,
  watch: process.Monitor,
  to_owner: Subject(Relayed),
  connection: native.Socket,
) -> Nil {
  let selector =
    process.new_selector()
    |> native.select_socket(connection, FromKernel)
    |> process.select_map(commands(process.self(), owner), FromOwner)
    |> process.select_specific_monitor(watch, fn(_) { OwnerDown })
  case process.selector_receive(selector, albedo_clock.delay_ms(100)) {
    Ok(FromKernel(native.Received(data))) -> {
      process.send(to_owner, Data(data))
      relay_loop(owner, watch, to_owner, connection)
    }
    Ok(FromKernel(native.Hangup)) -> process.send(to_owner, ExitStatus(0))
    Ok(FromKernel(native.Elsewhere)) ->
      relay_loop(owner, watch, to_owner, connection)
    Ok(FromOwner(Command(data))) -> {
      native.send(connection, data)
      relay_loop(owner, watch, to_owner, connection)
    }
    Ok(FromOwner(Close)) | Ok(OwnerDown) -> native.close_socket(connection)
    Error(Nil) -> {
      // Idle: drop frame garbage until the next message.
      let _hibernated = native.hibernate()
      relay_loop(owner, watch, to_owner, connection)
    }
  }
}
