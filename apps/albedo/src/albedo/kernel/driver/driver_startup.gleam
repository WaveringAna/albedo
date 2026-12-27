//// Kernel startup, bridge/relay/spare launch, handshake, and attach/reattach
//// reachability helpers for `albedo/kernel/driver`.

import albedo/kernel/driver/driver_codec
import albedo/kernel/driver/driver_probes
import albedo/kernel/driver/driver_shutdown
import albedo/kernel/driver/driver_wire
import albedo/kernel/process/launch
import albedo/kernel/process/native
import albedo/kernel/process/process_probe
import albedo/kernel/process/recovery
import albedo/kernel/process/spare.{type Spare}
import albedo/kernel/process/supervision.{type Proc, type Remote, Remote}
import albedo/kernel/protocol/frame as kernel_frame
import albedo/platform/host/environment as child_environment
import albedo/platform/host/python_tree
import albedo_clock
import albedo_file
import albedo_process
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Bridge, kernel and plugins, end to end. A kernel that exits fails at once
/// (exit status), and the bridge itself fails one that dies before it binds.
/// This only bounds a live one, which a busy machine can slow well past 10 s.
const startup_timeout_ms = 120_000

/// The bridge's exit status when no kernel is there.
const gone_status = 3

/// In the run directory (`albedo_link.SOCKET`).
const socket_name = "kernel.sock"

/// Bytes a unix socket path may take, with its NUL.
const sun_path = 104

/// A remote bridge's exit status when the workspace is no folder.
const no_folder = 4

/// ssh's own.
const ssh_failed = 255

const reattach_max_ms = 2000

/// The largest packet the driver reads.
const max_frame = 8_388_608

@internal
pub type Mode {
  StartMode
  AttachMode
}

@internal
pub type Trouble {
  InvalidHandshake
  Refused
  ExitStatus(Int)
  StartupTimeout
  OutboxUnavailable(String)
  Stopped
}

@internal
pub type StartupFail {
  FailLost
  FailUnavailable(String)
}

@internal
pub type BridgeConfig {
  BridgeConfig(
    python: String,
    bridge: String,
    cwd: String,
    remote: Option(Remote),
    spare: Option(Spare),
    modules: String,
    run_dir: String,
    kernel: String,
    token: String,
    grace: Int,
    in_seq: Int,
    current_bundle: Option(String),
    mode: Mode,
    on_launch_identity: fn(Pid, Dynamic) -> Result(Nil, Nil),
  )
}

@internal
pub type OpenedBridge {
  OpenedBridge(
    transport: driver_wire.Transport,
    bundle: Option(String),
    hello_by_offset_ms: Int,
  )
}

@internal
pub type StartupTick {
  TickLaunchIdentity(fields: Dynamic, reply: Subject(Nil))
  TickHostReply(id: String, reply: String)
  TickFlushAck
  TickOther
}

@internal
pub type StartupEvent {
  StartTick(StartupTick)
  StartKernel(native.Event)
  StartDown
}

@internal
pub type StartupDataOutcome(state) {
  StartupFrame(kernel_frame.Frame, state)
  StartupHello(Dynamic, state)
  StartupRefused(state)
  StartupSkip(state)
  StartupInvalid
}

@internal
pub type StartupHooks(state) {
  StartupHooks(
    now: fn(state) -> Int,
    is_remote: fn(state) -> Bool,
    is_greeted: fn(state) -> Bool,
    hello_by: fn(state) -> Int,
    cwd: fn(state) -> String,
    stale: fn(state) -> Option(driver_wire.Skew),
    is_gone: fn(state) -> Bool,
    select_conn: fn(process.Selector(StartupEvent), state) ->
      process.Selector(StartupEvent),
    select_ticks: fn(
      process.Selector(StartupEvent),
      fn(StartupTick) -> StartupEvent,
    ) -> process.Selector(StartupEvent),
    on_launch_identity: fn(state, Dynamic) -> state,
    on_host_reply: fn(state, String, String) -> state,
    on_flush_ack: fn(state) -> state,
    on_data: fn(state, BitArray) -> StartupDataOutcome(state),
    on_exit_status: fn(state, Int) -> state,
    on_ready: fn(state, kernel_frame.Frame) -> state,
    on_frame: fn(state, kernel_frame.Frame) -> state,
    on_hello: fn(state, Dynamic) -> Result(state, #(String, state)),
    on_keep_good: fn(state) -> Nil,
    on_started: fn(state) -> Nil,
    on_unreachable: fn(state, Trouble) -> Nil,
    on_no_hello_at_attach: fn(state) -> Nil,
    on_owner_down_attach: fn(state) -> Nil,
    on_fail: fn(state, StartupFail) -> Nil,
  )
}

@internal
pub fn startup_deadline(now: Int) -> Int {
  now + startup_timeout_ms
}

@internal
pub fn expected_bundle(
  remote: Option(Remote),
  fresh: Bool,
  bridge: String,
) -> Option(String) {
  // An attach may use any compatible staged bridge. Compare the kernel
  // with the daemon's build even when the current bundle is not staged.
  case remote, fresh {
    Some(_), False -> python_tree.digest(albedo_file.dirname(bridge))
    _, _ -> None
  }
}

/// A bridge that starts the kernel, or one that attaches to the running
/// one. The attach frame goes first either way: the token, what we have
/// seen, and how long the kernel may outlive a dropped connection. A remote
/// kernel's bridge is the same argv run over ssh, so a dropped ssh
/// connection is just a bridge that exited. A local kernel gets a relay.
@internal
pub fn open_bridge(config: BridgeConfig) -> Result(OpenedBridge, String) {
  let socket_fits =
    string.code_unit_size(config.run_dir)
    + string.code_unit_size("/" <> socket_name)
    < sun_path
  case config.remote {
    None if socket_fits -> open_relay(config)
    _ -> open_bridge_port(config)
  }
}

fn open_bridge_port(config: BridgeConfig) -> Result(OpenedBridge, String) {
  let #(args, cd) = case config.mode {
    StartMode -> #(["start", config.run_dir, config.modules], config.cwd)
    AttachMode -> #(["attach", config.run_dir], "/")
  }
  // A remote bridge's command line is fixed (albedo_ssh.py builds and
  // quotes it). Its arguments and folder go as the first frame instead.
  let #(executable, argv, directory, environment, first) = case config.remote {
    None -> #(
      native.python(config.python, "bridge"),
      ["-u", config.bridge, ..args],
      cd,
      child_environment.clean(),
      [],
    )
    Some(Remote(commands, _)) -> {
      let spec = case config.mode {
        StartMode -> [
          #("argv", json.array(args, json.string)),
          #("cwd", json.string(cd)),
        ]
        AttachMode -> [#("argv", json.array(args, json.string))]
      }
      let #(ssh, ssh_args, ssh_environment) =
        supervision.ssh_command(commands, commands.bridge)
      #(ssh, ssh_args, "/", ssh_environment, [
        json.object([#("bridge", json.object(spec))]) |> json.to_string,
      ])
    }
  }
  native.open(executable, [
    native.Binary,
    native.Packet(4),
    native.UseStdio,
    native.ExitStatus,
    native.Hide,
    native.Args(argv),
    native.Cd(directory),
    native.Env(environment),
  ])
  |> result.map(fn(port) {
    let transport = driver_wire.BridgePort(port)
    send_handshake(config, transport, first)
    OpenedBridge(
      transport:,
      bundle: config.current_bundle,
      hello_by_offset_ms: albedo_clock.delay_ms(reattach_max_ms),
    )
  })
}

/// The relay announces nothing, so the bundle a bridge would have announced
/// is read here, from the tree the kernel starts from.
fn open_relay(config: BridgeConfig) -> Result(OpenedBridge, String) {
  use cold <- result.try(case config.mode {
    StartMode -> {
      use _ <- result.try(ensure_run_dir(config.run_dir))
      Ok(
        Some(launch.Cold(
          config.python,
          [
            "-u",
            albedo_file.join(
              albedo_file.dirname(config.bridge),
              "albedo_kernel.py",
            ),
            "--run",
            config.run_dir,
            config.modules,
          ],
          config.cwd,
          config.token,
        )),
      )
    }
    AttachMode -> Ok(None)
  })
  let socket = config.run_dir <> "/" <> socket_name
  let owner = process.self()
  let spec =
    spare.Spec(config.cwd, config.run_dir, config.modules, config.token)
  let fallback = !python_tree.primary(config.bridge)
  let chosen = config.spare
  let kernel = config.kernel
  let remember = config.on_launch_identity
  let relay =
    process.spawn_unlinked(fn() {
      albedo_process.label(atom.create("albedo_relay"), kernel)
      launch.relay(owner, socket, fn() {
        case cold {
          None -> 0
          Some(cold) ->
            warm_launch(fallback, chosen, spec, cold, owner, remember)
        }
      })
    })
  let transport = driver_wire.RelayPid(relay)
  send_handshake(config, transport, [])
  Ok(OpenedBridge(
    transport:,
    bundle: python_tree.digest(albedo_file.dirname(config.bridge)),
    hello_by_offset_ms: albedo_clock.delay_ms(reattach_max_ms),
  ))
}

fn warm_launch(
  fallback: Bool,
  chosen: Option(Spare),
  spec: spare.Spec,
  cold: launch.Cold,
  owner: Pid,
  remember: fn(Pid, Dynamic) -> Result(Nil, Nil),
) -> Int {
  launch.start(
    fallback,
    chosen,
    fn() {
      spare.fork(spec, driver_shutdown.cleanup_spare, fn(fields) {
        remember(owner, fields)
      })
    },
    fn(chosen) { spare.adopt(chosen, spec) },
    fn() { launch.cold(cold) },
  )
}

/// The kernel chdirs into its run directory before anything else, so the
/// daemon makes it rather than trusting the entry script to: a replaced or
/// older entry script skips that step.
fn ensure_run_dir(run_dir: String) -> Result(Nil, String) {
  case albedo_file.make_parent(albedo_file.join(run_dir, "x")) {
    Ok(Nil) -> {
      let _chmod = albedo_file.change_mode(run_dir, 0o700)
      Ok(Nil)
    }
    Error(err) ->
      Error(
        "kernel run directory could not be made: " <> atom.to_string(err.reason),
      )
  }
}

fn send_handshake(
  config: BridgeConfig,
  transport: driver_wire.Transport,
  first: List(String),
) -> Nil {
  let attach =
    driver_wire.attach_frame(
      config.kernel,
      config.token,
      config.in_seq,
      config.grace,
    )
  list.each(list.append(first, [attach]), fn(frame) {
    driver_wire.send_transport(transport, bytes_tree.from_string(frame))
  })
}

/// A fresh local kernel that reached ready on the bundle its relay hashed
/// has its tree saved for fallback boots.
@internal
pub fn keep_good(
  remote: Option(Remote),
  bridge: String,
  bundle: Option(String),
  kernel_bundle: Option(String),
) -> Nil {
  case remote, bundle, kernel_bundle {
    None, Some(found), Some(declared) if found == declared ->
      python_tree.keep(bridge, found)
    _, _, _ -> Nil
  }
}

@internal
pub fn with_log_tail(
  remote: Option(Remote),
  run_dir: String,
  message: String,
) -> String {
  case driver_codec.read_log(remote, run_dir) {
    Ok(tail) -> message <> ": " <> tail
    Error(Nil) -> message
  }
}

fn out_of_step(stale: driver_wire.Skew) -> String {
  case stale {
    driver_wire.SkewProtocol ->
      "the python kernel speaks another protocol than this daemon: albedo's python bundle and daemon are out of step; reinstall or rebuild albedo"
    _ ->
      "the python kernel reports another bundle than its bridge: albedo's python files changed while it booted, or are out of step; try again"
  }
}

// ---- reachability ----

@internal
pub fn place(remote: Option(Remote)) -> recovery.Place {
  case remote {
    None -> recovery.Local
    Some(_) -> recovery.Remote
  }
}

/// Whether "no kernel there" is proof. A local kernel whose process is
/// still there is not gone: macOS refuses a connect once a kernel that
/// stopped accepting has a full backlog, which Linux does not refuse.
@internal
pub fn gone(remote: Option(Remote), target: Option(Proc)) -> Bool {
  case remote, driver_probes.local_pid(target) {
    None, Some(pid) ->
      recovery.confirmed_gone(recovery.Local, process_probe.exists(pid))
    _, _ -> True
  }
}

/// What the recorded process is doing: gone, stopped, or busy (anything
/// else, including a state that could not be read).
@internal
pub fn held_up(target: Option(Proc)) -> recovery.Reachability {
  case driver_probes.local_pid(target) {
    Some(pid) -> process_probe.reachability(pid)
    None -> recovery.Busy
  }
}

fn hello_deadline(
  is_remote: Bool,
  awaiting_hello: Bool,
  hello_by: Int,
  deadline: Int,
) -> Int {
  let location = case is_remote {
    True -> recovery.Remote
    False -> recovery.Local
  }
  recovery.hello_deadline(location, awaiting_hello, hello_by, deadline)
}

// ---- startup loop ----

/// Plugin setup can call the host or start a job before the ready
/// handshake. Admission and ownership stay responsive through the same
/// absolute boot deadline.
@internal
pub fn run(
  state: state,
  mode: Mode,
  deadline: Int,
  hooks: StartupHooks(state),
) -> Nil {
  let remote = hooks.is_remote(state)
  let attach = mode == AttachMode
  let awaiting = attach && !hooks.is_greeted(state)
  let after =
    int.max(
      1,
      hello_deadline(remote, awaiting, hooks.hello_by(state), deadline)
        - hooks.now(state),
    )
  let selector =
    process.new_selector()
    |> hooks.select_ticks(StartTick)
    |> hooks.select_conn(state)
    |> process.select_monitors(fn(_) { StartDown })
  case process.selector_receive(selector, after) {
    Ok(StartTick(TickLaunchIdentity(fields, identity))) -> {
      let next = hooks.on_launch_identity(state, fields)
      process.send(identity, Nil)
      run(next, mode, deadline, hooks)
    }
    Ok(StartTick(TickHostReply(id, answer))) ->
      run(hooks.on_host_reply(state, id, answer), mode, deadline, hooks)
    Ok(StartTick(TickFlushAck)) ->
      run(hooks.on_flush_ack(state), mode, deadline, hooks)
    Ok(StartTick(TickOther)) -> run(state, mode, deadline, hooks)
    Ok(StartKernel(native.Data(data))) ->
      startup_data(data, state, mode, attach, deadline, hooks)
    Ok(StartKernel(native.Eol(_))) | Ok(StartKernel(native.NoEol(_))) ->
      bad_handshake(state, attach, hooks)
    Ok(StartKernel(native.Exited(status))) ->
      startup_exited(state, status, attach, remote, hooks)
    Ok(StartKernel(_)) -> run(state, mode, deadline, hooks)
    Ok(StartDown) -> startup_down(state, attach, hooks)
    Error(Nil) -> startup_timeout(state, mode, remote, hooks)
  }
}

fn startup_data(
  data: BitArray,
  state: state,
  mode: Mode,
  attach: Bool,
  deadline: Int,
  hooks: StartupHooks(state),
) -> Nil {
  case bit_array.byte_size(data) <= max_frame {
    True -> startup_frame(data, state, mode, deadline, hooks)
    False -> bad_handshake(state, attach, hooks)
  }
}

fn startup_exited(
  state: state,
  status: Int,
  attach: Bool,
  remote: Bool,
  hooks: StartupHooks(state),
) -> Nil {
  let state = hooks.on_exit_status(state, status)
  case attach, status == gone_status, remote {
    True, True, _ ->
      case hooks.is_gone(state) {
        True -> hooks.on_fail(state, FailLost)
        False -> hooks.on_unreachable(state, Refused)
      }
    // Only "no kernel there" or a refusal proves a recorded kernel gone.
    // Any other end of an attach (ssh down, a socket that refuses us for
    // another reason, a timeout) is a connection that dropped: the
    // kernel stays ours and is attached again in the background.
    True, False, _ -> hooks.on_unreachable(state, ExitStatus(status))
    False, _, True if status == no_folder ->
      hooks.on_fail(
        state,
        FailUnavailable(hooks.cwd(state) <> " is not a folder there"),
      )
    False, _, True if status == ssh_failed ->
      hooks.on_fail(state, FailUnavailable("ssh to the kernel's host failed"))
    False, _, _ ->
      hooks.on_fail(state, FailUnavailable("python exited at startup"))
  }
}

fn startup_down(state: state, attach: Bool, hooks: StartupHooks(state)) -> Nil {
  case attach {
    True -> hooks.on_owner_down_attach(state)
    False -> hooks.on_fail(state, FailLost)
  }
}

fn startup_timeout(
  state: state,
  mode: Mode,
  remote: Bool,
  hooks: StartupHooks(state),
) -> Nil {
  let greeted = hooks.is_greeted(state)
  case mode {
    AttachMode if !greeted && !remote -> hooks.on_no_hello_at_attach(state)
    AttachMode -> hooks.on_unreachable(state, StartupTimeout)
    StartMode ->
      hooks.on_fail(state, FailUnavailable("python startup timed out"))
  }
}

fn bad_handshake(
  state: state,
  attach: Bool,
  hooks: StartupHooks(state),
) -> Nil {
  case attach {
    True -> hooks.on_unreachable(state, InvalidHandshake)
    False -> hooks.on_fail(state, FailUnavailable("invalid kernel handshake"))
  }
}

fn startup_frame(
  data: BitArray,
  state: state,
  mode: Mode,
  deadline: Int,
  hooks: StartupHooks(state),
) -> Nil {
  case hooks.on_data(state, data) {
    StartupFrame(frame, next) ->
      startup_wire_frame(frame, next, mode, deadline, hooks)
    StartupHello(greeting, next) ->
      startup_hello(greeting, next, mode, deadline, hooks)
    StartupRefused(next) -> hooks.on_fail(next, FailLost)
    StartupSkip(next) -> run(next, mode, deadline, hooks)
    StartupInvalid -> bad_handshake(state, mode == AttachMode, hooks)
  }
}

fn startup_wire_frame(
  frame: kernel_frame.Frame,
  next: state,
  mode: Mode,
  deadline: Int,
  hooks: StartupHooks(state),
) -> Nil {
  case frame.kind {
    kernel_frame.Ready -> startup_ready(frame, next, mode, hooks)
    kernel_frame.StartupError ->
      case decode.run(frame.body, decode.at(["message"], decode.string)) {
        Ok(message) -> hooks.on_fail(next, FailUnavailable(message))
        Error(_) -> run(hooks.on_frame(next, frame), mode, deadline, hooks)
      }
    _ -> run(hooks.on_frame(next, frame), mode, deadline, hooks)
  }
}

fn startup_hello(
  greeting: Dynamic,
  next: state,
  mode: Mode,
  deadline: Int,
  hooks: StartupHooks(state),
) -> Nil {
  case hooks.on_hello(next, greeting) {
    Ok(greeted) -> {
      let ready =
        decode.run(greeting, decode.at(["ready"], decode.bool)) == Ok(True)
      case ready && mode == AttachMode {
        True -> hooks.on_started(greeted)
        False -> run(greeted, mode, deadline, hooks)
      }
    }
    Error(#(reason, kept)) ->
      case mode {
        AttachMode -> hooks.on_unreachable(kept, OutboxUnavailable(reason))
        StartMode -> hooks.on_fail(kept, FailUnavailable(reason))
      }
  }
}

fn startup_ready(
  frame: kernel_frame.Frame,
  next: state,
  mode: Mode,
  hooks: StartupHooks(state),
) -> Nil {
  let next = hooks.on_ready(next, frame)
  case mode, hooks.stale(next) {
    // A kernel booted now from the current bundle can only be stale
    // when this daemon and that bundle disagree: swapping it would
    // boot another just like it, forever.
    StartMode, Some(stale) ->
      hooks.on_fail(next, FailUnavailable(out_of_step(stale)))
    StartMode, None -> {
      hooks.on_keep_good(next)
      hooks.on_started(next)
    }
    AttachMode, _ -> hooks.on_started(next)
  }
}
