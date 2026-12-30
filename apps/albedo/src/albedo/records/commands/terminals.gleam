//// Interactive pseudo-terminal sessions owned by the daemon.
////
//// Each terminal runs `priv/python/albedo_pty.py` over a 4-byte-framed port,
//// retains a bounded tail of output bytes so a reconnecting browser tab or
//// board switch restores the screen in place, and reaps its process group on
//// explicit close, idle expiry, or daemon shutdown.
////
//// One registered manager maps terminal ids to worker processes. Each worker
//// owns its port and answers its watchers. Control messages are served before
//// PTY output, which the credit window already bounds.

import albedo/platform/host/environment
import albedo/platform/host/process_name as python_name
import albedo/platform/host/python_tree
import albedo/records/commands/terminals/flow
import albedo_clock
import albedo_env/log
import albedo_file
import albedo_ports
import albedo_process
import albedo_process/actor_call
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const max_terminals = 32

const startup_timeout_ms = 10_000

const call_timeout_ms = 15_000

const history_limit = 262_144

const running_idle_ms = 1_800_000

const exited_idle_ms = 300_000

const frame_ready = 0

const frame_data = 1

const frame_resize = 2

const frame_exit = 2

const frame_stop = 3

const frame_signal = 4

const frame_credit = 5

/// Output frames the helper may send before the worker grants more. Sent in
/// the spec, so a helper only waits for credit when its worker grants it.
const output_window = 8

const stalled_ms = 30_000

/// A watcher whose mailbox holds more than this many messages is behind. Its
/// output is held (at most `pending_limit` bytes, newest kept) and retried
/// every `flush_ms` instead of growing its mailbox.
const watcher_backlog = 32

const pending_limit = 65_536

const flush_ms = 20

pub type Ready {
  TerminalReady(
    id: String,
    cwd: String,
    shell: String,
    cols: Int,
    rows: Int,
    running: Bool,
    exit_code: Option(Int),
    history: BitArray,
  )
}

/// What a worker tells each attached watcher.
pub type Event {
  TerminalOutput(BitArray)
  TerminalExited(Int)
  TerminalClosed
}

type ManagerMessage {
  Lookup(id: String, reply: Subject(Result(Subject(Control), Nil)))
  Ensure(
    id: String,
    cwd: String,
    shell: String,
    cols: Int,
    rows: Int,
    restart: Bool,
    caller: Pid,
    reply: Subject(Result(Subject(Control), String)),
  )
  Close(id: String, reply: Subject(Nil))
  StopAll(reply: Subject(Nil))
}

type ManagerEvent {
  Request(ManagerMessage)
  WorkerDown(Pid)
  Ignored
}

type Entry {
  Entry(pid: Pid, control: Subject(Control), monitor: Monitor)
}

type Manager {
  Manager(by_id: Dict(String, Entry), by_pid: Dict(Pid, String))
}

type Control {
  Attach(
    caller: Pid,
    notify: fn(Event) -> Nil,
    cols: Int,
    rows: Int,
    reply: Subject(Result(Ready, String)),
  )
  Detach(caller: Pid)
  Parsed(caller: Pid, bytes: Int)
  Input(BitArray)
  Resize(cols: Int, rows: Int)
  Signal(Int)
  Restart(caller: Pid)
  Stop
}

type WorkerEvent {
  Command(Control)
  WatcherDown(Pid)
  PortData(BitArray)
  PortExited(Int)
  IdleTimeout
  FlushOutput
  ViewersStalled
  Other
}

type Status {
  Running
  Exited(Int)
}

/// `held` is output kept for a watcher that is behind, with the bytes dropped
/// to stay within `pending_limit`.
type Watcher {
  Watcher(
    monitor: Monitor,
    notify: fn(Event) -> Nil,
    held: Option(#(BitArray, Int)),
    sent: Int,
    progress: Option(flow.Progress),
  )
}

type Worker {
  Worker(
    id: String,
    port: Option(Port),
    cwd: String,
    shell: String,
    cols: Int,
    rows: Int,
    status: Status,
    history: BitArray,
    /// Output from before the first attachment was never shown, so its
    /// queries (a prompt's CSI 6n) still wait for an answer.
    attached: Bool,
    watchers: Dict(Pid, Watcher),
    idle_timer: Option(process.Timer),
    flush_timer: Option(process.Timer),
    control: Subject(Control),
    idle: Subject(Nil),
    flush: Subject(Nil),
  )
}

pub fn attach(
  id: String,
  cwd: String,
  shell: String,
  cols: Int,
  rows: Int,
  restart: Bool,
  notify: fn(Event) -> Nil,
) -> Result(Ready, String) {
  use manager <- result.try(ensure_manager())
  let caller = process.self()
  let ensured =
    actor_call.try_call(manager, call_timeout_ms, fn(reply) {
      Ensure(id, cwd, shell, cols, rows, restart, caller, reply)
    })
  case ensured {
    Ok(Ok(worker)) -> attach_worker(worker, cols, rows, caller, notify)
    Ok(Error(reason)) -> Error(reason)
    Error(actor_call.CalleeDown) -> Error("terminal manager unavailable")
    Error(actor_call.TimedOut) -> Error("terminal startup timed out")
  }
}

fn attach_worker(
  worker: Subject(Control),
  cols: Int,
  rows: Int,
  caller: Pid,
  notify: fn(Event) -> Nil,
) -> Result(Ready, String) {
  case
    actor_call.try_call(worker, call_timeout_ms, fn(reply) {
      Attach(caller, notify, cols, rows, reply)
    })
  {
    Ok(outcome) -> outcome
    Error(actor_call.CalleeDown) -> Error("terminal closed")
    Error(actor_call.TimedOut) -> Error("terminal attach timed out")
  }
}

pub fn detach(id: String, caller: Pid) -> Nil {
  tell(id, Detach(caller))
}

/// The first zero opts the socket into cumulative live output receipts.
pub fn parsed(id: String, caller: Pid, bytes: Int) -> Nil {
  tell(id, Parsed(caller, bytes))
}

pub fn input(id: String, bytes: BitArray) -> Nil {
  use <- bool.guard(when: bit_array.byte_size(bytes) <= 0, return: Nil)
  tell(id, Input(bytes))
}

pub fn resize(id: String, cols: Int, rows: Int) -> Nil {
  tell(id, Resize(clamp_cols(cols), clamp_rows(rows)))
}

pub fn signal(id: String, signal: Int) -> Nil {
  use <- bool.guard(when: signal <= 0 || signal >= 64, return: Nil)
  tell(id, Signal(signal))
}

pub fn close(id: String) -> Nil {
  case process.named(name()) {
    Error(Nil) -> Nil
    Ok(_) -> {
      let _closed =
        actor_call.try_call(manager(), 5000, fn(reply) { Close(id, reply) })
      Nil
    }
  }
}

pub fn stop_all() -> Nil {
  case process.named(name()) {
    Error(Nil) -> Nil
    Ok(_) -> {
      let _stopped = actor_call.try_call(manager(), 5000, StopAll)
      Nil
    }
  }
}

fn tell(id: String, message: Control) -> Nil {
  case lookup_worker(id) {
    Ok(worker) -> process.send(worker, message)
    Error(Nil) -> Nil
  }
}

fn lookup_worker(id: String) -> Result(Subject(Control), Nil) {
  case process.named(name()) {
    Error(Nil) -> Error(Nil)
    Ok(_) ->
      case
        actor_call.try_call(manager(), 2000, fn(reply) { Lookup(id, reply) })
      {
        Ok(found) -> found
        Error(_) -> Error(Nil)
      }
  }
}

/// The manager's registered name. A fixed atom, so every caller and the
/// pressure test's inspection find the same process.
fn name() -> process.Name(ManagerMessage) {
  albedo_process.static_name(atom.create("albedo_terminals_manager"))
}

fn manager() -> Subject(ManagerMessage) {
  process.named_subject(name())
}

fn ensure_manager() -> Result(Subject(ManagerMessage), String) {
  case process.named(name()) {
    Ok(_) -> Ok(manager())
    Error(Nil) -> {
      let started = process.new_subject()
      let pid = process.spawn_unlinked(fn() { start_manager_process(started) })
      let monitor = process.monitor(pid)
      let outcome =
        process.new_selector()
        |> process.select(started)
        |> process.select_specific_monitor(monitor, fn(_) {
          Error("terminal manager exited")
        })
        |> process.selector_receive(5000)
      process.demonitor_process(monitor)
      case outcome {
        Ok(Ok(Nil)) -> Ok(manager())
        Ok(Error(reason)) -> Error(reason)
        Error(Nil) -> Error("terminal manager timed out")
      }
    }
  }
}

fn start_manager_process(started: Subject(Result(Nil, String))) -> Nil {
  case process.register(process.self(), name()) {
    Ok(Nil) -> {
      process.send(started, Ok(Nil))
      manager_loop(Manager(dict.new(), dict.new()))
    }
    Error(Nil) ->
      case process.named(name()) {
        Ok(_) -> process.send(started, Ok(Nil))
        Error(Nil) ->
          process.send(started, Error("could not start terminal manager"))
      }
  }
}

fn manager_loop(state: Manager) -> Nil {
  let event = receive_manager_event()
  case event {
    Request(Lookup(id, reply)) -> {
      process.send(
        reply,
        dict.get(state.by_id, id) |> result.map(fn(entry) { entry.control }),
      )
      manager_loop(state)
    }
    Request(Ensure(id, cwd, shell, cols, rows, restart, caller, reply)) ->
      ensure_terminal(state, id, cwd, shell, cols, rows, restart, caller, reply)
    Request(Close(id, reply)) -> {
      let state = case dict.get(state.by_id, id) {
        Ok(entry) -> {
          process.demonitor_process(entry.monitor)
          stop_worker_sync(entry, Stop)
          Manager(
            by_id: dict.delete(state.by_id, id),
            by_pid: dict.delete(state.by_pid, entry.pid),
          )
        }
        Error(Nil) -> state
      }
      process.send(reply, Nil)
      manager_loop(state)
    }
    Request(StopAll(reply)) -> {
      dict.each(state.by_id, fn(_, entry) {
        process.demonitor_process(entry.monitor)
        stop_worker_sync(entry, Stop)
      })
      process.send(reply, Nil)
      manager_loop(Manager(dict.new(), dict.new()))
    }
    WorkerDown(pid) ->
      case dict.get(state.by_pid, pid) {
        Ok(id) ->
          manager_loop(Manager(
            by_id: dict.delete(state.by_id, id),
            by_pid: dict.delete(state.by_pid, pid),
          ))
        Error(Nil) -> manager_loop(state)
      }
    Ignored -> manager_loop(state)
  }
}

fn ensure_terminal(
  state: Manager,
  id: String,
  cwd: String,
  shell: String,
  cols: Int,
  rows: Int,
  restart: Bool,
  caller: Pid,
  reply: Subject(Result(Subject(Control), String)),
) -> Nil {
  case dict.get(state.by_id, id) {
    Ok(entry) if !restart -> {
      process.send(reply, Ok(entry.control))
      manager_loop(state)
    }
    Ok(old) -> {
      process.demonitor_process(old.monitor)
      stop_worker_sync(old, Restart(caller))
      spawn_into_manager(
        Manager(
          by_id: dict.delete(state.by_id, id),
          by_pid: dict.delete(state.by_pid, old.pid),
        ),
        id,
        cwd,
        shell,
        cols,
        rows,
        reply,
      )
    }
    Error(Nil) ->
      case dict.size(state.by_id) >= max_terminals {
        True -> {
          process.send(
            reply,
            Error("terminal limit reached (at most 32 open terminals)"),
          )
          manager_loop(state)
        }
        False -> spawn_into_manager(state, id, cwd, shell, cols, rows, reply)
      }
  }
}

fn receive_manager_event() -> ManagerEvent {
  process.new_selector()
  |> process.select_map(manager(), Request)
  |> process.select_monitors(fn(down) {
    case down {
      process.ProcessDown(pid:, ..) -> WorkerDown(pid)
      process.PortDown(..) -> Ignored
    }
  })
  |> process.select_other(fn(_) { Ignored })
  |> process.selector_receive_forever
}

fn spawn_into_manager(
  state: Manager,
  id: String,
  cwd: String,
  shell: String,
  cols: Int,
  rows: Int,
  reply: Subject(Result(Subject(Control), String)),
) -> Nil {
  case start_worker(id, cwd, shell, clamp_cols(cols), clamp_rows(rows)) {
    Ok(#(pid, control)) -> {
      let monitor = process.monitor(pid)
      process.send(reply, Ok(control))
      manager_loop(Manager(
        by_id: dict.insert(state.by_id, id, Entry(pid, control, monitor)),
        by_pid: dict.insert(state.by_pid, pid, id),
      ))
    }
    Error(reason) -> {
      process.send(reply, Error(reason))
      manager_loop(state)
    }
  }
}

/// Asks a worker to stop and waits up to two seconds before killing it.
fn stop_worker_sync(entry: Entry, message: Control) -> Nil {
  let monitor = process.monitor(entry.pid)
  process.send(entry.control, message)
  let stopped =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2000)
  case stopped {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      albedo_process.unlink_and_kill(entry.pid)
      process.demonitor_process(monitor)
    }
  }
}

fn start_worker(
  id: String,
  cwd: String,
  shell: String,
  cols: Int,
  rows: Int,
) -> Result(#(Pid, Subject(Control)), String) {
  let started = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      // The port is linked to its worker. Trapping keeps a port's exit from
      // ending the worker before it reports the shell's status.
      process.trap_exits(True)
      case open_pty_port(cwd, shell, cols, rows) {
        Ok(#(port, actual_cwd, actual_shell)) -> {
          let control = process.new_subject()
          let idle = process.new_subject()
          process.send(started, Ok(control))
          worker_loop(Worker(
            id:,
            port: Some(port),
            cwd: actual_cwd,
            shell: actual_shell,
            cols:,
            rows:,
            status: Running,
            history: <<>>,
            attached: False,
            watchers: dict.new(),
            idle_timer: Some(schedule_idle(idle, Running)),
            flush_timer: None,
            control:,
            idle:,
            flush: process.new_subject(),
          ))
        }
        Error(reason) -> {
          log.error("open_pty_port failed: " <> reason)
          process.send(started, Error(reason))
        }
      }
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select(started)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("terminal process failed to start")
    })
    |> process.selector_receive(startup_timeout_ms)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ok(control)) -> Ok(#(pid, control))
    Ok(Error(reason)) -> Error(reason)
    Error(Nil) -> {
      albedo_process.unlink_and_kill(pid)
      Error("terminal startup timed out")
    }
  }
}

fn open_pty_port(
  cwd: String,
  shell: String,
  cols: Int,
  rows: Int,
) -> Result(#(Port, String, String), String) {
  use #(python, kernel_script) <- result.try(
    python_tree.local_paths()
    |> result.map_error(fn(err) {
      let python_tree.Unavailable(detail) = err
      detail
    }),
  )
  let script =
    albedo_file.join(albedo_file.dirname(kernel_script), "albedo_pty.py")
  let executable = process_name(python, charlist.from_string("pty"))
  use port <- result.try(
    albedo_protect.attempt(fn() {
      albedo_ports.open(executable, [
        albedo_ports.Binary,
        albedo_ports.Packet(4),
        albedo_ports.UseStdio,
        albedo_ports.ExitStatus,
        albedo_ports.Hide,
        albedo_ports.Args(["-u", script]),
        albedo_ports.Env(environment.clean()),
      ])
    })
    |> result.map_error(fn(crash) { "could not spawn terminal: " <> crash }),
  )
  let spec =
    [
      #("cwd", json.string(cwd)),
      #("cols", json.int(cols)),
      #("rows", json.int(rows)),
      #("credit", json.int(output_window)),
    ]
    |> list.append(case shell {
      "" -> []
      _ -> [#("shell", json.string(shell))]
    })
  albedo_ports.command(
    port,
    bit_array.from_string(json.to_string(json.object(spec))),
  )
  await_ready(port, cwd, albedo_clock.monotonic_ms() + startup_timeout_ms)
}

fn await_ready(
  port: Port,
  fallback_cwd: String,
  deadline: Int,
) -> Result(#(Port, String, String), String) {
  case
    albedo_ports.next(port, int.max(0, deadline - albedo_clock.monotonic_ms()))
  {
    Ok(albedo_ports.Data(<<tag, ready:bytes>>)) if tag == frame_ready -> {
      let decoder = {
        use cwd <- decode.optional_field("cwd", fallback_cwd, decode.string)
        use shell <- decode.optional_field("shell", "sh", decode.string)
        decode.success(#(cwd, shell))
      }
      let #(cwd, shell) =
        json.parse_bits(ready, decoder)
        |> result.unwrap(#(fallback_cwd, "sh"))
      Ok(#(port, cwd, shell))
    }
    Ok(albedo_ports.Exited(_)) -> Error("shell exited during startup")
    Ok(_) -> await_ready(port, fallback_cwd, deadline)
    Error(Nil) -> {
      albedo_ports.close(port)
      Error("timed out waiting for pty")
    }
  }
}

fn worker_loop(state: Worker) -> Nil {
  let control =
    process.new_selector()
    |> process.select_map(state.control, Command)
    |> process.select_monitors(fn(down) {
      case down {
        process.ProcessDown(pid:, ..) -> WatcherDown(pid)
        process.PortDown(..) -> Other
      }
    })
  let event = case process.selector_receive(control, 0) {
    Ok(event) -> event
    Error(Nil) -> {
      let all =
        control
        |> process.select_map(state.idle, fn(_) { IdleTimeout })
        |> process.select_map(state.flush, fn(_) { FlushOutput })
      case state.port, paused(state.watchers) {
        // Leave the helper's bounded frames in the mailbox. Without a port
        // read it gets no more credit. Controls and watcher monitors stay live.
        Some(_), True ->
          process.selector_receive(all, stalled_ms)
          |> result.unwrap(ViewersStalled)
        Some(port), False ->
          all
          |> process.select_record(tag: port, fields: 1, mapping: port_event)
          |> process.select_other(fn(_) { Other })
          |> process.selector_receive_forever
        None, _ -> process.selector_receive_forever(all)
      }
    }
  }
  handle(event, state)
}

fn port_event(message: Dynamic) -> WorkerEvent {
  let data = {
    use tag <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case atom.to_string(tag) {
      "data" -> decode.success(PortData(bytes))
      _ -> decode.failure(Other, "data")
    }
  }
  let exited = {
    use tag <- decode.field(0, atom.decoder())
    use status <- decode.field(1, decode.int)
    case atom.to_string(tag) {
      "exit_status" -> decode.success(PortExited(status))
      _ -> decode.failure(Other, "exit_status")
    }
  }
  decode.run(message, decode.at([1], decode.one_of(data, [exited])))
  |> result.unwrap(Other)
}

fn handle(event: WorkerEvent, state: Worker) -> Nil {
  case event {
    Command(Attach(caller, notify, cols, rows, reply)) ->
      handle_attach(state, caller, notify, cols, rows, reply)
    Command(Detach(caller)) | WatcherDown(caller) ->
      worker_loop(remove_watcher(caller, state))
    Command(Parsed(caller, bytes)) -> worker_loop(receipt(state, caller, bytes))
    ViewersStalled -> {
      broadcast(state.watchers, TerminalClosed)
      worker_loop(
        list.fold(dict.keys(state.watchers), state, fn(worker, pid) {
          remove_watcher(pid, worker)
        }),
      )
    }
    Command(Input(bytes)) -> {
      send_running(state, <<frame_data, bytes:bits>>)
      worker_loop(state)
    }
    Command(Resize(cols, rows)) -> worker_loop(maybe_resize(state, cols, rows))
    Command(Signal(signal)) -> {
      send_running(state, <<frame_signal, signal>>)
      worker_loop(state)
    }
    PortData(frame) -> handle_port_data(state, frame)
    FlushOutput ->
      worker_loop(flush_output(Worker(..state, flush_timer: None), False))
    PortExited(status) -> handle_port_exited(state, status)
    IdleTimeout -> handle_idle_timeout(state)
    Command(Restart(caller)) -> restart_worker(state, caller)
    Command(Stop) -> {
      cancel_idle(state)
      shutdown_port(state.port)
      broadcast(state.watchers, TerminalClosed)
    }
    Other -> worker_loop(state)
  }
}

fn handle_port_data(state: Worker, frame: BitArray) -> Nil {
  case frame {
    <<tag, chunk:bits>> if tag == frame_data -> {
      send_port(state.port, <<frame_credit, 1:16>>)
      worker_loop(deliver_output(
        Worker(..state, history: append_history(state.history, chunk)),
        chunk,
      ))
    }
    <<tag, code:32-big-signed>> if tag == frame_exit -> {
      close_port(state.port)
      worker_loop(exited(state, code))
    }
    _ -> worker_loop(state)
  }
}

fn handle_port_exited(state: Worker, status: Int) -> Nil {
  case state.status {
    Running -> worker_loop(exited(state, status))
    Exited(_) -> worker_loop(Worker(..state, port: None))
  }
}

fn handle_idle_timeout(state: Worker) -> Nil {
  case dict.is_empty(state.watchers) {
    True -> shutdown_port(state.port)
    False -> worker_loop(Worker(..state, idle_timer: None))
  }
}

fn restart_worker(state: Worker, caller: Pid) -> Nil {
  cancel_idle(state)
  shutdown_port(state.port)
  dict.each(state.watchers, fn(pid, watcher) {
    case pid == caller {
      True -> Nil
      False -> notify_watcher(watcher.notify, TerminalClosed)
    }
  })
}

fn handle_attach(
  state: Worker,
  caller: Pid,
  notify: fn(Event) -> Nil,
  cols: Int,
  rows: Int,
  reply: Subject(Result(Ready, String)),
) -> Nil {
  let history = state.history
  let state = cancel_idle(state)
  case dict.get(state.watchers, caller) {
    Ok(old) -> process.demonitor_process(old.monitor)
    Error(Nil) -> Nil
  }
  // Only the first viewer receives the early shell bytes as live output.
  let sent = case state.attached {
    True -> 0
    False -> bit_array.byte_size(history)
  }
  let watchers =
    dict.insert(
      state.watchers,
      caller,
      Watcher(process.monitor(caller), notify, None, sent, None),
    )
  let state =
    maybe_resize(Worker(..state, watchers:), clamp_cols(cols), clamp_rows(rows))
  case state.attached {
    True -> process.send(reply, Ok(ready(state)))
    False -> {
      // The first viewer gets the shell's early output live, after its
      // ready frame, so the terminal answers what it asked.
      process.send(reply, Ok(ready(Worker(..state, history: <<>>))))
      case history {
        <<>> -> Nil
        _ -> notify_watcher(notify, TerminalOutput(history))
      }
    }
  }
  worker_loop(Worker(..state, attached: True))
}

fn exited(state: Worker, code: Int) -> Worker {
  let flushed = flush_output(state, True)
  broadcast(flushed.watchers, TerminalExited(code))
  let stopped = Worker(..flushed, port: None, status: Exited(code))
  case dict.is_empty(state.watchers) {
    True -> reset_idle(stopped)
    False -> stopped
  }
}

fn send_running(state: Worker, data: BitArray) -> Nil {
  case state.status {
    Running -> send_port(state.port, data)
    Exited(_) -> Nil
  }
}

fn maybe_resize(state: Worker, cols: Int, rows: Int) -> Worker {
  use <- bool.guard(
    when: cols == state.cols && rows == state.rows,
    return: state,
  )
  send_running(state, <<frame_resize, cols:16, rows:16>>)
  Worker(..state, cols:, rows:)
}

fn ready(state: Worker) -> Ready {
  let #(running, exit_code) = case state.status {
    Running -> #(True, None)
    Exited(code) -> #(False, Some(code))
  }
  TerminalReady(
    id: state.id,
    cwd: state.cwd,
    shell: state.shell,
    cols: state.cols,
    rows: state.rows,
    running:,
    exit_code:,
    history: state.history,
  )
}

fn remove_watcher(caller: Pid, state: Worker) -> Worker {
  case dict.get(state.watchers, caller) {
    Ok(watcher) -> {
      process.demonitor_process(watcher.monitor)
      let state = Worker(..state, watchers: dict.delete(state.watchers, caller))
      case dict.is_empty(state.watchers) {
        True -> reset_idle(state)
        False -> state
      }
    }
    Error(Nil) -> state
  }
}

fn cancel_idle(state: Worker) -> Worker {
  case state.idle_timer {
    None -> state
    Some(timer) -> {
      process.cancel_timer(timer)
      let _drained = process.receive(state.idle, 0)
      Worker(..state, idle_timer: None)
    }
  }
}

fn reset_idle(state: Worker) -> Worker {
  let state = cancel_idle(state)
  Worker(..state, idle_timer: Some(schedule_idle(state.idle, state.status)))
}

fn schedule_idle(idle: Subject(Nil), status: Status) -> process.Timer {
  let delay = case status {
    Running -> running_idle_ms
    Exited(_) -> exited_idle_ms
  }
  albedo_clock.send_after(idle, delay, Nil)
}

fn append_history(history: BitArray, chunk: BitArray) -> BitArray {
  keep_tail(<<history:bits, chunk:bits>>, history_limit)
}

fn keep_tail(bytes: BitArray, limit: Int) -> BitArray {
  let size = bit_array.byte_size(bytes)
  use <- bool.guard(when: size <= limit, return: bytes)
  bit_array.slice(bytes, size - limit, limit)
  |> result.unwrap(bytes)
}

fn broadcast(watchers: Dict(Pid, Watcher), event: Event) -> Nil {
  dict.each(watchers, fn(_, watcher) { notify_watcher(watcher.notify, event) })
}

fn notify_watcher(notify: fn(Event) -> Nil, event: Event) -> Nil {
  let _notified = albedo_protect.attempt(fn() { notify(event) })
  Nil
}

fn full(watcher: Watcher) -> Bool {
  flow.full(watcher.progress, watcher.sent)
}

fn paused(watchers: Dict(Pid, Watcher)) -> Bool {
  !dict.is_empty(watchers)
  && list.all(dict.values(watchers), fn(watcher) {
    full(watcher) || { watcher.progress != None && watcher.held != None }
  })
}

fn receipt(state: Worker, caller: Pid, bytes: Int) -> Worker {
  case dict.get(state.watchers, caller) {
    Error(_) -> state
    Ok(watcher) -> {
      let progress =
        flow.receipt(
          watcher.progress,
          watcher.sent,
          bytes,
          albedo_clock.monotonic_ms(),
        )
      use <- bool.guard(when: progress == watcher.progress, return: state)
      let watcher = Watcher(..watcher, progress:)
      let watchers = dict.insert(state.watchers, caller, watcher)
      let state = Worker(..state, watchers:)
      case watcher.held {
        None -> state
        Some(_) -> flush_output(state, False)
      }
    }
  }
}

fn send_output(watcher: Watcher, chunk: BitArray) -> Watcher {
  notify_watcher(watcher.notify, TerminalOutput(chunk))
  Watcher(
    ..watcher,
    held: None,
    sent: watcher.sent + bit_array.byte_size(chunk),
  )
}

/// Sends output to each watcher that keeps up, and holds it for one that is
/// behind (or already holding some, so its bytes stay in order).
fn deliver_output(state: Worker, chunk: BitArray) -> Worker {
  let watchers =
    dict.map_values(state.watchers, fn(pid, watcher) {
      case watcher.held {
        None ->
          case full(watcher) || behind(pid) {
            False -> send_output(watcher, chunk)
            True -> Watcher(..watcher, held: Some(hold(<<>>, 0, chunk)))
          }
        Some(#(held, skipped)) ->
          Watcher(..watcher, held: Some(hold(held, skipped, chunk)))
      }
    })
  schedule_flush(Worker(..state, watchers:))
}

/// Sends held output to watchers that have caught up, or to all when `force`.
fn flush_output(state: Worker, force: Bool) -> Worker {
  let watchers =
    dict.map_values(state.watchers, fn(pid, watcher) {
      case watcher.held {
        Some(#(held, skipped)) ->
          case force || { !full(watcher) && !behind(pid) } {
            True -> send_output(watcher, held_output(held, skipped))
            False -> watcher
          }
        None -> watcher
      }
    })
  schedule_flush(Worker(..state, watchers:))
}

fn schedule_flush(state: Worker) -> Worker {
  case state.flush_timer {
    Some(_) -> state
    None ->
      case
        list.any(dict.values(state.watchers), fn(watcher) {
          watcher.held != None && !full(watcher)
        })
      {
        True ->
          Worker(
            ..state,
            flush_timer: Some(albedo_clock.send_after(
              state.flush,
              flush_ms,
              Nil,
            )),
          )
        False -> state
      }
  }
}

fn behind(pid: Pid) -> Bool {
  case
    decode.run(process_info(pid, MessageQueueLen), decode.at([1], decode.int))
  {
    Ok(length) -> length > watcher_backlog
    Error(_) -> False
  }
}

fn hold(held: BitArray, skipped: Int, chunk: BitArray) -> #(BitArray, Int) {
  let combined = <<held:bits, chunk:bits>>
  let excess = bit_array.byte_size(combined) - pending_limit
  case excess > 0 {
    True -> #(keep_tail(combined, pending_limit), skipped + excess)
    False -> #(combined, skipped)
  }
}

fn held_output(held: BitArray, skipped: Int) -> BitArray {
  case skipped {
    0 -> held
    _ -> <<
      "\r\n\u{1b}[0m[albedo: skipped ":utf8,
      int.to_string(skipped):utf8,
      " bytes of output while this view was behind]\r\n":utf8,
      held:bits,
    >>
  }
}

/// Asks the helper to stop, waits 300 ms for its exit, then closes the port.
fn shutdown_port(port: Option(Port)) -> Nil {
  case port {
    None -> Nil
    Some(port) -> {
      albedo_ports.command(port, <<frame_stop>>)
      await_exit(port, albedo_clock.monotonic_ms() + 300)
    }
  }
}

fn await_exit(port: Port, deadline: Int) -> Nil {
  case
    albedo_ports.next(port, int.max(0, deadline - albedo_clock.monotonic_ms()))
  {
    Ok(albedo_ports.Exited(_)) -> Nil
    Ok(_) -> await_exit(port, deadline)
    Error(Nil) -> albedo_ports.close(port)
  }
}

fn send_port(port: Option(Port), data: BitArray) -> Nil {
  case port {
    Some(port) -> albedo_ports.command(port, data)
    None -> Nil
  }
}

fn close_port(port: Option(Port)) -> Nil {
  case port {
    Some(port) -> albedo_ports.close(port)
    None -> Nil
  }
}

fn clamp_cols(cols: Int) -> Int {
  int.clamp(cols, 2, 500)
}

fn clamp_rows(rows: Int) -> Int {
  int.clamp(rows, 1, 200)
}

type ProcessInfoItem {
  MessageQueueLen
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: ProcessInfoItem) -> Dynamic

fn process_name(python: String, role: Charlist) -> String {
  python_name.python(python, charlist.to_string(role))
}
