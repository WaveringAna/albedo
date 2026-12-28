//// Single-use spare kernels and the daemon's zygote.
////
//// A custodian process owns one spare's channel, a port to a fresh
//// interpreter (`albedo_spare.py`) or a connection to a child the zygote
//// (`albedo_zygote.py`) forked, until the spare is adopted or stopped.
//// Cleanup is the kernel driver's checked process stop, passed in. No
//// protocol state or runtime pool accounting lives here. The readiness and
//// zygote policy is `launch.gleam`, and the adopted environment is
//// `environment.gleam`.

import albedo/kernel/process/launch.{type Adoption, Missing, Ready, Unconfirmed}
import albedo/kernel/process/native
import albedo/platform/host/environment
import albedo/platform/host/python_tree
import albedo_clock
import albedo_env
import albedo_file
import albedo_process
import albedo_process/atomic
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

const startup_ms = 120_000

const helper_wait_ms = 4000

const socket_name = "kernel.sock"

const zygote_idle_ms = 60_000

/// A spare's handle. It keeps the spare's checked identity (`fields`, the
/// readiness line) and its cleanup if the custodian dies. Only that custodian
/// publishes adoption. `settled` is 1 once adoption or cleanup is
/// acknowledged, and is reclaimed with the handle.
pub type Spare {
  Spare(
    custodian: Pid,
    settled: Atomics,
    fields: Dynamic,
    cleanup: fn(Dynamic) -> Result(Nil, String),
  )
}

/// A one-slot `atomics` array shared by a handle and its custodian.
pub type Atomics =
  atomic.Atomic

/// The session a spare adopts.
pub type Spec {
  Spec(cwd: String, run_dir: String, modules: String, token: String)
}

/// What a custodian is asked, on the subject `calls` names.
pub type Call {
  Stop(reply: Subject(Result(Nil, String)))
  Adopt(reply: Subject(Adoption), spec: Spec)
  /// Its starter gave up waiting: clean up and end.
  Retire
}

/// A custodian's calls. The tag is fixed, so a handle needs only the pid.
fn calls(custodian: Pid) -> Subject(Call) {
  process.unsafely_create_subject(
    custodian,
    atom.to_dynamic(atom.create("albedo_spare")),
  )
}

/// Starts a custodian for `owner` over a spare that has imported `modules`.
/// It ends with the owner.
pub fn start(
  owner: Pid,
  modules: List(String),
  cleanup: fn(Dynamic) -> Result(Nil, String),
) -> Result(Spare, String) {
  let reply = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() { custodian(owner, modules, reply, cleanup) })
  await_start(pid, reply)
}

fn await_start(
  pid: Pid,
  reply: Subject(Result(Spare, String)),
) -> Result(Spare, String) {
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, Error)
  case process.selector_receive(selector, startup_ms) {
    Ok(Ok(started)) -> {
      process.demonitor_process(monitor)
      started
    }
    Ok(Error(down)) -> Error(down_text(down))
    Error(Nil) -> {
      process.send(calls(pid), Retire)
      process.demonitor_process(monitor)
      Error("spare startup timed out")
    }
  }
}

fn down_text(down: process.Down) -> String {
  case down.reason {
    process.Normal -> "normal"
    process.Killed -> "killed"
    process.Abnormal(reason) -> native.term_text(reason)
  }
}

/// Whether the spare is still unused and its custodian alive.
pub fn current(spare: Spare) -> Bool {
  atomic.get(spare.settled, 1) == 0 && process.is_alive(spare.custodian)
}

/// Ends an unused spare. A dead custodian's spare is cleaned up here, from
/// the identity the handle kept.
pub fn stop(spare: Spare) -> Result(Nil, String) {
  case atomic.get(spare.settled, 1) {
    1 -> Ok(Nil)
    _ ->
      case request(spare.custodian, Stop) {
        Error(CustodianLost) ->
          case atomic.get(spare.settled, 1) {
            1 -> Ok(Nil)
            _ -> spare.cleanup(spare.fields)
          }
        Error(Unanswered) -> Error("spare did not answer")
        Ok(result) -> result
      }
  }
}

/// Adoption consumes eligibility. Failed cleanup keeps the custodian for
/// stop. Only confirmed loss permits a fresh launch.
pub fn adopt(spare: Spare, spec: Spec) -> Adoption {
  case atomic.get(spare.settled, 1) {
    1 -> Missing
    _ ->
      case request(spare.custodian, Adopt(_, spec)) {
        Ok(adoption) -> adoption
        Error(_) -> Unconfirmed
      }
  }
}

type Unreplied {
  CustodianLost
  Unanswered
}

fn request(
  custodian: Pid,
  make: fn(Subject(reply)) -> Call,
) -> Result(reply, Unreplied) {
  let reply = process.new_subject()
  let monitor = process.monitor(custodian)
  process.send(calls(custodian), make(reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(CustodianLost) })
  let result =
    process.selector_receive(selector, startup_ms + helper_wait_ms)
    |> result.unwrap(Error(Unanswered))
  process.demonitor_process(monitor)
  result
}

/// A spare's stdio: a port to a fresh interpreter, or a connection to a child
/// the zygote forked for it. Both carry the same lines.
type Channel {
  PortChannel(Port)
  SocketChannel(native.Socket)
}

type Readied {
  Imported(channel: Channel, fields: Dynamic)
  /// A zygote whose bundle changed refused the fork.
  StaleZygote
  NotReady(String)
  OwnerDown
}

fn custodian(
  owner: Pid,
  modules: List(String),
  parent: Subject(Result(Spare, String)),
  cleanup: fn(Dynamic) -> Result(Nil, String),
) -> Nil {
  process.trap_exits(True)
  let watch = process.monitor(owner)
  let readied = case zygote_path(owner, modules) {
    Some(path) ->
      case ready(connect_channel(path), Some(watch)) {
        StaleZygote -> ready(spare_port(modules), Some(watch))
        NotReady(reason) -> {
          native.log(ZygoteForkFailed(reason))
          ready(spare_port(modules), Some(watch))
        }
        forked -> forked
      }
    None -> ready(spare_port(modules), Some(watch))
  }
  case readied {
    Imported(channel, fields) ->
      custody(channel, watch, fields, cleanup, parent)
    NotReady(reason) -> process.send(parent, Error(reason))
    StaleZygote -> process.send(parent, Error("spare zygote is stale"))
    OwnerDown -> Nil
  }
}

/// Hands the parent a handle to a ready spare and keeps it until it is
/// adopted or stopped. The handle's cleanup marks the spare settled once
/// cleanup is confirmed.
fn custody(
  channel: Channel,
  watch: Monitor,
  fields: Dynamic,
  cleanup: fn(Dynamic) -> Result(Nil, String),
  parent: Subject(Result(Spare, String)),
) -> Nil {
  let pid = decode.run(fields, decode.at(["pid"], decode.int))
  albedo_process.label(
    atom.create("albedo_spare"),
    int.to_string(result.unwrap(pid, 0)),
  )
  let settled = atomic.new(1)
  let checked = fn(value) {
    case cleanup(value) {
      Ok(Nil) -> {
        atomic.put(settled, 1, 1)
        Ok(Nil)
      }
      failed -> failed
    }
  }
  process.send(parent, Ok(Spare(process.self(), settled, fields, checked)))
  wait(Held(channel, watch, fields, checked, settled))
}

/// A custodian for `owner` over a spare whose program `open` starts in it,
/// taken as past its readiness line with `fields`. The startup path reaches
/// the same custody after reading that line. Tests use this to choose the
/// spare's program.
pub fn hold(
  owner: Pid,
  open: fn() -> Port,
  fields: Dynamic,
  cleanup: fn(Dynamic) -> Result(Nil, String),
) -> Spare {
  let reply = process.new_subject()
  let custodian =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      let watch = process.monitor(owner)
      custody(PortChannel(open()), watch, fields, cleanup, reply)
    })
  // nolint: assert_ok_pattern -- The fixture requires a ready custodian; await_start retires late starters.
  let assert Ok(spare) = await_start(custodian, reply)
  spare
}

fn spare_port(modules: List(String)) -> Result(Channel, String) {
  case python_tree.paths() {
    Error(python_tree.Unavailable(reason)) -> Error(reason)
    Ok(#(python, bridge)) -> {
      let script =
        albedo_file.join(albedo_file.dirname(bridge), "albedo_spare.py")
      native.open(native.python(python, "spare"), [
        native.Binary,
        native.Line(1_048_576),
        native.UseStdio,
        native.Eof,
        native.Hide,
        native.Args([
          "-u",
          script,
          albedo_env.lookup("ALBEDO_HOME") |> option.unwrap(""),
          preload_argument(modules),
        ]),
        native.Env(environment.clean()),
      ])
      |> result.map(PortChannel)
    }
  }
}

/// The modules a spare or the zygote imports, as its last argument.
fn preload_argument(modules: List(String)) -> String {
  json.to_string(json.array(modules, json.string))
}

fn connect_channel(path: String) -> Result(Channel, String) {
  native.connect(
    path,
    [
      native.Local,
      native.SocketBinary,
      native.Lines,
      native.Buffer(1_048_576),
      native.Active(True),
    ],
    Some(1000),
  )
  |> result.map(SocketChannel)
}

type ChannelEvent {
  LineRead(BitArray)
  ChannelClosed
  ChannelExited
  Down
  Asked(Call)
  Elsewhere
}

/// The events of one channel, and of the owner's monitor when watched.
fn channel_selector(
  channel: Channel,
  watch: Option(Monitor),
) -> process.Selector(ChannelEvent) {
  let selector = case channel {
    PortChannel(port) ->
      process.new_selector()
      |> native.select(native.port_to_dynamic(port), fn(event) {
        case event {
          native.Eol(line) -> LineRead(line)
          native.Closed -> ChannelClosed
          _ -> Elsewhere
        }
      })
    SocketChannel(socket) ->
      process.new_selector()
      |> native.select_socket(socket, fn(event) {
        case event {
          native.Received(data) -> LineRead(trim_newline(data))
          native.Hangup -> ChannelClosed
          native.Elsewhere -> Elsewhere
        }
      })
  }
  case watch {
    Some(monitor) ->
      process.select_specific_monitor(selector, monitor, fn(_) { Down })
    None -> selector
  }
}

fn trim_newline(data: BitArray) -> BitArray {
  let size = bit_array.byte_size(data)
  case bit_array.slice(data, size - 1, 1) {
    Ok(<<"\n":utf8>>) ->
      bit_array.slice(data, 0, size - 1) |> result.unwrap(data)
    _ -> data
  }
}

/// The first line a spare writes, within the startup budget.
fn ready(channel: Result(Channel, String), watch: Option(Monitor)) -> Readied {
  case channel {
    Error(reason) -> NotReady(reason)
    Ok(channel) -> {
      let selector = channel_selector(channel, watch)
      first_line(channel, selector, albedo_clock.monotonic_ms() + startup_ms)
    }
  }
}

fn first_line(
  channel: Channel,
  selector: process.Selector(ChannelEvent),
  deadline: Int,
) -> Readied {
  let left = int.max(0, deadline - albedo_clock.monotonic_ms())
  case process.selector_receive(selector, left) {
    Ok(LineRead(line)) ->
      case launch.readiness(line) {
        launch.Imported(fields) -> Imported(channel, fields)
        launch.Stale -> {
          close(channel)
          StaleZygote
        }
        launch.Invalid -> {
          close(channel)
          NotReady("invalid spare readiness")
        }
      }
    Ok(ChannelClosed) | Ok(ChannelExited) -> {
      close(channel)
      NotReady("spare exited before imports completed")
    }
    Ok(Down) -> {
      close(channel)
      OwnerDown
    }
    Ok(Asked(_)) | Ok(Elsewhere) -> first_line(channel, selector, deadline)
    Error(Nil) -> {
      close(channel)
      NotReady("spare imports timed out")
    }
  }
}

fn send_line(channel: Channel, data: BitArray) -> Nil {
  case channel {
    PortChannel(port) -> native.command(port, bytes_tree.from_bit_array(data))
    SocketChannel(socket) ->
      native.send(socket, bytes_tree.from_bit_array(data))
  }
}

fn close(channel: Channel) -> Nil {
  case channel {
    PortChannel(port) -> native.close(port)
    SocketChannel(socket) -> native.close_socket(socket)
  }
}

fn channel_dynamic(channel: Channel) -> Dynamic {
  case channel {
    PortChannel(port) -> native.port_to_dynamic(port)
    SocketChannel(socket) -> native.socket_to_dynamic(socket)
  }
}

/// A custodian's spare.
type Held {
  Held(
    channel: Channel,
    watch: Monitor,
    fields: Dynamic,
    cleanup: fn(Dynamic) -> Result(Nil, String),
    settled: Atomics,
  )
}

/// The custodian's calls, with the channel and owner events.
fn held_selector(held: Held) -> process.Selector(ChannelEvent) {
  let exits = channel_dynamic(held.channel)
  channel_selector(held.channel, Some(held.watch))
  |> process.select_map(calls(process.self()), Asked)
  |> process.select_other(fn(message) {
    case native.exit_of(message, exits) {
      True -> ChannelExited
      False -> Elsewhere
    }
  })
}

fn wait(held: Held) -> Nil {
  case process.selector_receive_forever(held_selector(held)) {
    Asked(Stop(reply)) ->
      case spare_cleanup(held) {
        Ok(Nil) -> process.send(reply, Ok(Nil))
        failed -> {
          process.send(reply, failed)
          failed_wait(held)
        }
      }
    Asked(Adopt(reply, spec)) -> {
      send_line(held.channel, adoption(spec))
      let result =
        adoption_result(
          held.channel,
          Some(held.watch),
          held.fields,
          spec.run_dir,
          held.cleanup,
        )
      case result {
        Ready -> atomic.put(held.settled, 1, 1)
        _ -> Nil
      }
      process.send(reply, result)
      case atomic.get(held.settled, 1) {
        1 -> Nil
        _ -> failed_wait(held)
      }
    }
    Asked(Retire) | Down | ChannelClosed | ChannelExited -> retire(held)
    LineRead(_) | Elsewhere -> wait(held)
  }
}

fn retire(held: Held) -> Nil {
  case spare_cleanup(held) {
    Ok(Nil) -> Nil
    Error(reason) -> {
      native.log(SpareCleanupFailed(reason))
      failed_wait(held)
    }
  }
}

/// An uncertain spare is consumed, but its identity stays available to stop.
fn failed_wait(held: Held) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(calls(process.self()), Asked)
    |> process.select_specific_monitor(held.watch, fn(_) { Down })
    |> process.select_other(fn(_) { Elsewhere })
  case process.selector_receive_forever(selector) {
    Asked(Stop(reply)) -> {
      let result = spare_cleanup(held)
      process.send(reply, result)
      case result {
        Ok(Nil) -> Nil
        Error(_) -> failed_wait(held)
      }
    }
    Asked(Adopt(reply, _)) -> {
      process.send(reply, Unconfirmed)
      failed_wait(held)
    }
    Asked(Retire) | Down -> retire(held)
    _ -> failed_wait(held)
  }
}

fn spare_cleanup(held: Held) -> Result(Nil, String) {
  close(held.channel)
  held.cleanup(held.fields)
}

/// The adopted kernel closes its stdout once its socket listens. A spare
/// that died closes it too, so the socket decides.
fn adoption_result(
  channel: Channel,
  watch: Option(Monitor),
  fields: Dynamic,
  run_dir: String,
  cleanup: fn(Dynamic) -> Result(Nil, String),
) -> Adoption {
  let selector = channel_selector(channel, watch)
  adoption_wait(
    channel,
    selector,
    fields,
    run_dir,
    cleanup,
    albedo_clock.monotonic_ms() + startup_ms,
  )
}

fn adoption_wait(
  channel: Channel,
  selector: process.Selector(ChannelEvent),
  fields: Dynamic,
  run_dir: String,
  cleanup: fn(Dynamic) -> Result(Nil, String),
  deadline: Int,
) -> Adoption {
  let left = int.max(0, deadline - albedo_clock.monotonic_ms())
  case process.selector_receive(selector, left) {
    Ok(ChannelClosed) ->
      case
        native.connect(
          run_dir <> "/" <> socket_name,
          [native.Local],
          Some(1000),
        )
      {
        Ok(connection) -> {
          native.close_socket(connection)
          close(channel)
          Ready
        }
        Error(_) -> cleaned(channel, fields, cleanup)
      }
    Ok(Down) | Error(Nil) -> cleaned(channel, fields, cleanup)
    Ok(_) ->
      adoption_wait(channel, selector, fields, run_dir, cleanup, deadline)
  }
}

/// Confirmed cleanup proves the spare is gone; anything else is uncertain.
fn cleaned(
  channel: Channel,
  fields: Dynamic,
  cleanup: fn(Dynamic) -> Result(Nil, String),
) -> Adoption {
  close(channel)
  case cleanup(fields) {
    Ok(Nil) -> Missing
    Error(_) -> Unconfirmed
  }
}

/// The one line a spare adopts: the session's identity and the environment
/// a launched kernel gets.
fn adoption(spec: Spec) -> BitArray {
  let environment =
    json.dict(environment.adopted(), fn(name) { name }, json.string)
  let line =
    json.object([
      #("cwd", json.string(spec.cwd)),
      #("run_dir", json.string(spec.run_dir)),
      #("modules", json.string(spec.modules)),
      #("token", json.string(spec.token)),
      #("environment", environment),
    ])
    |> json.to_string
  <<line:utf8, "\n":utf8>>
}

/// A cold open adopts a fork of the running zygote when there is one. Cold
/// fallback requires an unavailable zygote or confirmed cleanup, never an
/// uncertain adoption. `remember` records the fork's identity with the
/// driver before adoption can fail.
pub fn fork(
  spec: Spec,
  cleanup: fn(Dynamic) -> Result(Nil, String),
  remember: fn(Dynamic) -> Result(Nil, Nil),
) -> Adoption {
  case native.whereis_pid(zygote_name()) {
    None -> Missing
    Some(holder) ->
      case zygote_ask(holder, AnyAsker) {
        None -> Missing
        Some(path) -> forked_adopt(path, spec, cleanup, remember)
      }
  }
}

/// Adopts a fork of the zygote listening at `path`.
pub fn forked_adopt(
  path: String,
  spec: Spec,
  cleanup: fn(Dynamic) -> Result(Nil, String),
  remember: fn(Dynamic) -> Result(Nil, Nil),
) -> Adoption {
  case ready(connect_channel(path), None) {
    Imported(channel, fields) ->
      case remember(fields) {
        Ok(Nil) -> {
          send_line(channel, adoption(spec))
          adoption_result(channel, None, fields, spec.run_dir, cleanup)
        }
        Error(Nil) -> {
          close(channel)
          let _cleaned = cleanup(fields)
          Unconfirmed
        }
      }
    StaleZygote -> Missing
    NotReady(reason) -> {
      native.log(ZygoteForkFailed(reason))
      Missing
    }
    OwnerDown -> Missing
  }
}

// The zygote: one interpreter per daemon that imported what a spare imports
// and forks a child per spare, when launch.gleam enables it. It serves the
// first runtime owner that asks, stops with that owner, and exits on its own
// once the bundle changes, so the next spare starts a fresh one.

type Asker {
  AnyAsker
  OwnerAsker(Pid)
}

type ZygoteCall {
  PathRequest(reply: Subject(Option(String)), asker: Asker)
}

fn zygote_name() -> Atom {
  atom.create("albedo_zygote")
}

fn zygote_calls(holder: Pid) -> Subject(ZygoteCall) {
  process.unsafely_create_subject(holder, atom.to_dynamic(zygote_name()))
}

fn zygote_ask(holder: Pid, asker: Asker) -> Option(String) {
  let reply = process.new_subject()
  let monitor = process.monitor(holder)
  process.send(zygote_calls(holder), PathRequest(reply, asker))
  let selector =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) { None })
  let path =
    process.selector_receive(selector, startup_ms) |> result.unwrap(None)
  process.demonitor_process(monitor)
  path
}

/// The zygote's socket for `owner`, or None to use a port. The first spare
/// starts the zygote with its `modules`; the runtime passes every spare the
/// same list.
fn zygote_path(owner: Pid, modules: List(String)) -> Option(String) {
  use <- bool.guard(when: !launch.zygote_enabled(), return: None)
  let holder = case native.whereis_pid(zygote_name()) {
    Some(holder) -> holder
    None -> zygote_holder(owner, modules)
  }
  zygote_ask(holder, OwnerAsker(owner))
}

/// The holder is registered before it starts, so spares warming together
/// share one zygote rather than one of them starting a spare directly.
fn zygote_holder(owner: Pid, modules: List(String)) -> Pid {
  let go = atom.to_dynamic(atom.create("albedo_zygote_start"))
  let pid =
    process.spawn_unlinked(fn() {
      let started = process.unsafely_create_subject(process.self(), go)
      let _started = process.receive_forever(started)
      zygote_start(owner, modules)
    })
  case native.register(zygote_name(), pid) {
    Ok(Nil) -> {
      process.send(process.unsafely_create_subject(pid, go), Nil)
      pid
    }
    Error(Nil) -> {
      albedo_process.unlink_and_kill(pid)
      case native.whereis_pid(zygote_name()) {
        None -> zygote_holder(owner, modules)
        Some(holder) -> holder
      }
    }
  }
}

fn zygote_start(owner: Pid, modules: List(String)) -> Nil {
  albedo_process.label(atom.create("albedo_zygote"), "")
  let watch = process.monitor(owner)
  let directory =
    albedo_file.join(
      albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp"),
      "albedo-z-"
        <> albedo_env.os_pid()
        <> "-"
        <> int.to_string(native.unique()),
    )
  let path = albedo_file.join(directory, "s")
  let made = albedo_file.make_directory(directory)
  case made, python_tree.paths() {
    Ok(Nil), Ok(#(python, bridge)) -> {
      let _chmod = albedo_file.change_mode(directory, 0o700)
      let script =
        albedo_file.join(albedo_file.dirname(bridge), "albedo_zygote.py")
      run_zygote_port(owner, watch, python, script, path, modules)
    }
    Error(err), _ ->
      native.log(ZygoteFailed(
        "make_dir " <> directory <> ": " <> atom.to_string(err.reason),
      ))
    _, Error(python_tree.Unavailable(reason)) ->
      native.log(ZygoteFailed(reason))
  }
  let _deleted = albedo_file.delete_tree(directory)
  Nil
}

fn run_zygote_port(
  owner: Pid,
  watch: Monitor,
  python: String,
  script: String,
  path: String,
  modules: List(String),
) -> Nil {
  case
    native.open(native.python(python, "zygote"), [
      native.Binary,
      native.Line(1_048_576),
      native.UseStdio,
      native.Eof,
      native.Hide,
      native.Args(["-u", script, path, preload_argument(modules)]),
      native.Env(environment.clean()),
    ])
  {
    Ok(port) -> {
      let selector =
        process.new_selector()
        |> native.select(native.port_to_dynamic(port), fn(event) { event })
      case zygote_ready(selector, albedo_clock.monotonic_ms() + startup_ms) {
        Ok(Nil) ->
          zygote_loop(
            owner,
            watch,
            port,
            path,
            albedo_clock.delay_ms(zygote_idle_ms),
          )
        Error(reason) -> native.log(ZygoteFailed(reason))
      }
      native.close(port)
    }
    Error(reason) -> native.log(ZygoteFailed(reason))
  }
}

fn zygote_ready(
  selector: process.Selector(native.Event),
  deadline: Int,
) -> Result(Nil, String) {
  let left = int.max(0, deadline - albedo_clock.monotonic_ms())
  case process.selector_receive(selector, left) {
    Ok(native.Eol(_)) -> Ok(Nil)
    Ok(native.Closed) -> Error("exited before it was ready")
    Ok(_) -> zygote_ready(selector, deadline)
    Error(Nil) -> Error("imports timed out")
  }
}

type Zygote {
  Path(ZygoteCall)
  PortEvent(native.Event)
  OwnerGone
}

/// Serve fork requests for the zygote on `port`, listening at `path`, until
/// `idle_ms` pass without one, the port closes, or `owner` exits; the
/// daemon's zygote waits a minute. A test runs it over a port of its own.
pub fn serve_zygote(owner: Pid, port: Port, path: String, idle_ms: Int) -> Nil {
  zygote_loop(owner, process.monitor(owner), port, path, idle_ms)
}

/// The path the zygote served by `holder` listens at, as a fork asks for it.
pub fn zygote_path_of(holder: Pid) -> Option(String) {
  zygote_ask(holder, AnyAsker)
}

/// It exits once `idle_ms` pass with no fork asked of it. The next spare
/// starts another.
fn zygote_loop(
  owner: Pid,
  watch: Monitor,
  port: Port,
  path: String,
  idle_ms: Int,
) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(zygote_calls(process.self()), Path)
    |> process.select_specific_monitor(watch, fn(_) { OwnerGone })
    |> native.select(native.port_to_dynamic(port), PortEvent)
  case process.selector_receive(selector, idle_ms) {
    Ok(Path(PathRequest(reply, asker))) -> {
      process.send(reply, case asker {
        AnyAsker -> Some(path)
        OwnerAsker(asking) if asking == owner -> Some(path)
        OwnerAsker(_) -> None
      })
      zygote_loop(owner, watch, port, path, idle_ms)
    }
    Ok(PortEvent(native.Closed)) | Ok(OwnerGone) | Error(Nil) -> Nil
    Ok(PortEvent(_)) -> zygote_loop(owner, watch, port, path, idle_ms)
  }
}

/// Owner events in the daemon log.
type Event {
  ZygoteForkFailed(String)
  ZygoteFailed(String)
  SpareCleanupFailed(String)
}
