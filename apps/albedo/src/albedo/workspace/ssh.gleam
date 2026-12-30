//// Remote hosts as albedo reaches them over ssh: one probe opens the
//// ControlMaster, prepares the kernel environment, stages the bundle, and answers
//// what the host is. The daemon's kernels, the `/hosts` routes and the
//// model's own `remote.connect()` share the same control sockets.
//// robot-docs/kernel.md has the remote section.
////
//// Every operation is the host's. The values they answer with, a host's
//// `Failure` and `Observation`, are the SDK's (`sdk/hosts`), so extensions
//// read them through the `hosts` capability core's `locations` builds.

import albedo/platform/host/environment
import albedo/platform/host/process_name
import albedo/platform/host/python_tree
import albedo_bytes
import albedo_bytes/term
import albedo_clock
import albedo_file
import albedo_ports
import albedo_process
import albedo_process/actor_call
import albedo_sdk/hosts.{
  type Failure, type Observation, NeedsAuth, Observation, Unreachable,
  Unsupported, Warming,
}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

/// A host that is ready for a kernel.
pub type Host {
  Host(
    target: String,
    os: String,
    arch: String,
    home: String,
    cpus: Int,
    commands: Commands,
  )
}

/// What the daemon runs on a host, built (and quoted) by albedo_ssh.py:
/// the ssh argv up to and including the target, then one of the complete
/// remote commands. Their inputs travel on stdin.
pub type Commands {
  Commands(
    argv: List(String),
    bridge: String,
    signal: String,
    remove: String,
    gather: String,
    /// `albedo_transfer_relay.py`: framed calls to the host's own daemon.
    relay: String,
    /// `albedo_bridge.py promote`: a visiting kernel's promotion, its id first on stdin.
    promote: String,
    auth_sock: Option(String),
  )
}

/// Allow the probe helper to finish and the cache to deliver its answer.
pub const boot_wait_ms = 610_000

/// The host, probed now unless a recent answer is cached.
pub fn ready(target: String, wait_ms: Int) -> Result(Host, Failure) {
  ready_in(Cache(server()), target, wait_ms)
}

/// The probe cache a daemon shares, or one a test starts with its own
/// prober.
pub opaque type Cache {
  Cache(Subject(Message))
}

/// Probes `target`, telling `step` what it is doing past connecting, and
/// answers the probe's JSON line. The daemon's runs `albedo_ssh.py probe`.
pub type Prober =
  fn(String, fn(String) -> Nil) -> String

/// A cache of its own, probing with `prober`, for a test to drive.
pub fn start_cache(prober: Prober) -> Cache {
  // nolint: assert_ok_pattern -- A private cache handle requires a successfully started actor.
  let assert Ok(actor.Started(data:, ..)) = cache_actor(prober) |> actor.start
  Cache(data)
}

/// `ready` on `cache`.
pub fn ready_in(
  cache: Cache,
  target: String,
  wait_ms: Int,
) -> Result(Host, Failure) {
  let Cache(subject) = cache
  case
    actor_call.try_call(subject, wait_ms, Probe(target, _))
    |> result.replace_error(Nil)
  {
    Ok(answer) -> decoded(answer)
    Error(Nil) -> Error(Warming)
  }
}

/// The host for a connection about to be made: a recent ready answer, or
/// what a probe started (or joined) now finds. Unlike `ready`, a failure
/// cached in the last few seconds is not answered again: a move or a finish
/// that connects now must not be refused for a host that came back since.
pub fn reach(target: String, wait_ms: Int) -> Result(Host, Failure) {
  reach_in(Cache(server()), target, wait_ms)
}

/// `reach` on `cache`.
pub fn reach_in(
  cache: Cache,
  target: String,
  wait_ms: Int,
) -> Result(Host, Failure) {
  let Cache(subject) = cache
  case
    actor_call.try_call(subject, wait_ms, Reach(target, _))
    |> result.replace_error(Nil)
  {
    Ok(answer) -> decoded(answer)
    Error(Nil) -> Error(Warming)
  }
}

/// Bring an original snapshot into the daemon's archive before the old
/// remote run directory is removed. The helper verifies its digest on disk.
pub fn fetch_snapshot(
  target: String,
  source: String,
  archive: String,
  digest: String,
) -> Result(Nil, String) {
  helper(["fetch-snapshot", target, source, archive, digest], 125_000, None)
  |> result.replace(Nil)
}

/// The host as a recent probe found it, without waiting: a stale or missing
/// answer starts a probe in the background and reads as still warming.
pub fn known(target: String) -> Result(Host, Failure) {
  known_in(Cache(server()), target)
}

/// `known` on `cache`.
fn known_in(cache: Cache, target: String) -> Result(Host, Failure) {
  let Cache(subject) = cache
  case actor_call.try_call(subject, call_ms, Peek(target, _)) {
    Ok(Ok(answer)) -> decoded(answer)
    Ok(Error(Nil)) | Error(_) -> Error(Warming)
  }
}

/// The host's home directory, for resolving `host:~/x`.
pub fn home(target: String) -> Result(String, String) {
  ready(target, 30_000)
  |> result.map(fn(host) { host.home })
  |> result.map_error(hosts.describe(target, _))
}

/// Read cached facts without starting a probe, or explicitly start/join one.
pub fn observe(target: String, start: Bool) -> Observation {
  let #(answer, probing) = case observe_cached(target, start) {
    Ok(answer) -> #(decoded(answer), False)
    Error(probing) -> #(Error(Warming), probing)
  }
  case answer {
    Ok(host) ->
      Observation(target, "ready", None, Some(facts(host)), None, None)
    Error(NeedsAuth(detail, control)) ->
      Observation(target, "needs_auth", Some(detail), None, Some(control), None)
    Error(Unreachable(detail)) ->
      Observation(target, "unreachable", Some(detail), None, None, None)
    Error(Unsupported(detail)) ->
      Observation(target, "unsupported", Some(detail), None, None, None)
    Error(Warming) ->
      Observation(
        target,
        case probing {
          True -> "probing"
          False -> "unknown"
        },
        None,
        None,
        None,
        case probing {
          True ->
            case step(target) {
              "staging" -> Some("staging")
              _ -> None
            }
          False -> None
        },
      )
  }
}

/// What a ready host's probe found, as an observation shows it.
fn facts(host: Host) -> hosts.Facts {
  hosts.Facts(os: host.os, arch: host.arch, home: host.home, cpus: host.cpus)
}

/// The `Host` names of ~/.ssh/config and its includes, patterns left out.
pub fn config_hosts() -> List(String) {
  config_hosts_json()
  |> result.try(fn(answer) {
    json.parse(answer, decode.list(decode.string)) |> result.replace_error(Nil)
  })
  |> result.unwrap([])
}

fn decoded(answer: String) -> Result(Host, Failure) {
  let decoder = {
    use state <- decode.field("state", decode.string)
    use detail <- decode.optional_field("detail", "", decode.string)
    case state {
      "ready" -> {
        use target <- decode.field("host", decode.string)
        use os <- decode.field("os", decode.string)
        use arch <- decode.field("arch", decode.string)
        use home <- decode.field("home", decode.string)
        use cpus <- decode.field("cpus", decode.int)
        use commands <- decode.then(commands_decoder())
        decode.success(Ok(Host(target, os, arch, home, cpus, commands)))
      }
      "needs_auth" -> {
        use control <- decode.optional_field("control", "", decode.string)
        decode.success(Error(NeedsAuth(detail, control)))
      }
      "unsupported" -> decode.success(Error(Unsupported(detail)))
      _ -> decode.success(Error(Unreachable(detail)))
    }
  }
  json.parse(answer, decoder)
  |> result.unwrap(Error(Unreachable("the host probe answered badly")))
}

/// The commands for a host whose home is already known, without reaching
/// it: a kernel recorded there can be attached again once ssh is back.
pub fn offline(
  target: String,
  home: String,
  run_dir: Option(String),
) -> Result(Commands, String) {
  use answer <- result.try(
    helper(["commands", target, home, ..option.values([run_dir])], 30_000, None)
    |> result.replace_error("albedo_ssh.py could not build the commands"),
  )
  json.parse(answer, commands_decoder())
  |> result.replace_error("albedo_ssh.py answered badly")
}

fn commands_decoder() -> decode.Decoder(Commands) {
  use argv <- decode.field("argv", decode.list(decode.string))
  use bridge <- decode.field("bridge", decode.string)
  use signal <- decode.field("signal", decode.string)
  use remove <- decode.field("remove", decode.string)
  use gather <- decode.field("gather", decode.string)
  use relay <- decode.field("relay", decode.string)
  use promote <- decode.field("promote", decode.string)
  use auth_sock <- decode.optional_field(
    "auth_sock",
    None,
    decode.optional(decode.string),
  )
  decode.success(Commands(
    argv,
    bridge,
    signal,
    remove,
    gather,
    relay,
    promote,
    auth_sock,
  ))
}

/// One gather on the host (priv/python/albedo_gather.py): its snapshot for
/// a request, within the deadline.
pub fn gather(
  host: Host,
  request: Json,
  timeout_ms: Int,
) -> Result(String, String) {
  gather_with(host.target, host.commands, request, timeout_ms)
}

/// Read project inputs through helpers already on the host. A first visit
/// still provisions the bundle to obtain those helpers.
pub fn gather_project(
  target: String,
  run_dir: Option(String),
  request: Json,
  timeout_ms: Int,
) -> Result(String, String) {
  let gather_existing = fn() {
    use commands <- result.try(offline(target, "", run_dir))
    gather_with(target, commands, request, timeout_ms)
  }
  case run_dir {
    Some(_) -> gather_existing()
    None -> {
      let cached = case observe_cached(target, False) {
        Ok(answer) -> decoded(answer)
        Error(_) -> Error(Warming)
      }
      case cached {
        Ok(host) -> gather(host, request, timeout_ms)
        Error(_) ->
          gather_uncached(target, gather_existing, request, timeout_ms)
      }
    }
  }
}

fn gather_uncached(
  target: String,
  gather_existing: fn() -> Result(String, String),
  request: Json,
  timeout_ms: Int,
) -> Result(String, String) {
  case gather_existing() {
    Ok(_) as existing -> existing
    Error(_) -> {
      use host <- result.try(
        ready(target, 10_000)
        |> result.map_error(hosts.describe(target, _)),
      )
      gather(host, request, timeout_ms)
    }
  }
}

fn gather_with(
  target: String,
  commands: Commands,
  request: Json,
  timeout_ms: Int,
) -> Result(String, String) {
  exec(
    commands.argv,
    commands.gather,
    commands.auth_sock,
    json.to_string(request) <> "\n",
    timeout_ms,
  )
  |> result.map_error(fn(why) {
    "gathering on " <> target <> " failed: " <> why
  })
}

/// the request contains the kernel token. never put it in a command or log the reply
pub fn promote(
  host: Host,
  visit: String,
  request: Json,
) -> Result(Nil, String) {
  let #(command, auth_sock, input) = case host.target {
    "iroh://" <> _ -> #("promote", None, json.to_string(request) <> "\n")
    _ -> #(
      host.commands.promote,
      host.commands.auth_sock,
      visit <> "\n" <> json.to_string(request) <> "\n",
    )
  }
  case exec(host.commands.argv, command, auth_sock, input, 15_000) {
    Ok("accepted\n") -> Ok(Nil)
    _ -> Error("the visiting kernel did not confirm the handoff")
  }
}

/// One remote command over ssh, `input` written to its stdin: its stdout
/// once it exits 0 within `timeout_ms`, else why not.
fn exec(
  argv: List(String),
  command: String,
  auth_sock: Option(String),
  input: String,
  timeout_ms: Int,
) -> Result(String, String) {
  use port <- result.try(
    open_remote(argv, command, auth_sock, [
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.UseStdio,
      albedo_ports.Hide,
    ]),
  )
  albedo_ports.command(port, bit_array.from_string(input))
  collect(port, [], albedo_clock.monotonic_ms() + timeout_ms, None, <<>>)
}

/// Opens `command` on a remote host: `argv` is the ssh program and its
/// options, ending with the target. The child gets the daemon's cleaned
/// environment, with `auth_sock` as its `SSH_AUTH_SOCK` when given.
pub fn open_remote(
  argv: List(String),
  command: String,
  auth_sock: Option(String),
  settings: List(albedo_ports.Setting),
) -> Result(Port, String) {
  case argv {
    [] -> Error("ssh command is empty")
    [ssh, ..options] -> {
      let environment = case auth_sock {
        Some(sock) -> [
          #(charlist.from_string("SSH_AUTH_SOCK"), dynamic_charlist(sock)),
          ..environment.clean()
        ]
        None -> environment.clean()
      }
      case albedo_ports.find_executable(ssh) {
        Error(Nil) -> Error("ssh not found on PATH")
        Ok(executable) ->
          albedo_ports.start(executable, [
            albedo_ports.Args(list.append(options, [command])),
            albedo_ports.Env(environment),
            ..settings
          ])
      }
    }
  }
}

fn dynamic_charlist(text: String) -> Dynamic {
  term.to_dynamic(charlist.from_string(text))
}

// ---------------------------------------------------------------------------
// The probe cache: what each host looked like when albedo last probed it,
// and the probes in flight. A ready answer is kept for a minute and a failure
// for five seconds. Asking again while a probe runs joins it instead of
// starting another.

const ready_ms = 60_000

const failed_ms = 5000

/// A cold provision can probe the host, upload the bundle, fetch and stage
/// uv, then install Python and build the environment. The per-step limits
/// in albedo_ssh.py and albedo_uv.py total nine minutes before SSH setup.
const helper_ms = 600_000

/// How long a cache question other than `probe` waits for the cache.
const call_ms = 5000

type Message {
  Probe(target: String, reply: Subject(String))
  /// As `Probe`, but a cached failure is probed again.
  Reach(target: String, reply: Subject(String))
  Peek(target: String, reply: Subject(Result(String, Nil)))
  Observe(target: String, refresh: Bool, reply: Subject(Result(String, Bool)))
  Step(target: String, reply: Subject(String))
  Probed(target: String, answer: String)
  Stepped(target: String, step: String)
}

type State {
  State(
    self: Subject(Message),
    /// Each host's last answer and the monotonic time it expires.
    hosts: Dict(String, #(String, Int)),
    /// Each running probe's waiting callers.
    running: Dict(String, List(Subject(String))),
    /// What each running probe is doing past connecting.
    steps: Dict(String, String),
    prober: Prober,
  )
}

/// Cached facts and whether a probe is running. Only an explicit refresh
/// starts or joins a probe, discarding the previous answer first.
fn observe_cached(target: String, refresh: Bool) -> Result(String, Bool) {
  actor_call.try_call(server(), call_ms, Observe(target, refresh, _))
  |> result.unwrap(Error(False))
}

/// What a running probe is doing past connecting: `staging` while it copies
/// albedo's bundle to the host, "" otherwise.
pub fn step(target: String) -> String {
  actor_call.try_call(server(), call_ms, Step(target, _))
  |> result.unwrap("")
}

/// The `Host` names of ~/.ssh/config and its includes, as a JSON list.
fn config_hosts_json() -> Result(String, Nil) {
  helper(["hosts"], 15_000, None) |> result.replace_error(Nil)
}

/// The cache, started by whichever caller needs it first. It is unlinked,
/// so it outlives that caller.
fn server() -> Subject(Message) {
  let name = albedo_process.static_name(atom.create("albedo_ssh"))
  case process.named(name) {
    Ok(_) -> Nil
    Error(Nil) -> {
      let started = cache_actor(run) |> actor.named(name) |> actor.start
      // A losing start finds the name taken; the winner serves.
      case started {
        Ok(actor.Started(pid:, ..)) -> process.unlink(pid)
        Error(_) -> Nil
      }
    }
  }
  process.named_subject(name)
}

fn cache_actor(
  prober: Prober,
) -> actor.Builder(State, Message, Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    State(self, dict.new(), dict.new(), dict.new(), prober)
    |> actor.initialised
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Probe(target, reply) -> probe_cached(state, target, reply, False)
    Reach(target, reply) -> probe_cached(state, target, reply, True)
    Peek(target, reply) ->
      case fresh(state, target) {
        Ok(answer) -> {
          process.send(reply, Ok(answer))
          actor.continue(state)
        }
        Error(Nil) -> {
          process.send(reply, Error(Nil))
          actor.continue(start(state, target, None))
        }
      }
    Observe(target, refresh, reply) ->
      observe_target(state, target, refresh, reply)
    Step(target, reply) -> {
      process.send(reply, dict.get(state.steps, target) |> result.unwrap(""))
      actor.continue(state)
    }
    Probed(target, answer) -> {
      dict.get(state.running, target)
      |> result.unwrap([])
      |> list.each(process.send(_, answer))
      actor.continue(
        State(
          ..state,
          hosts: dict.insert(state.hosts, target, #(
            answer,
            albedo_clock.monotonic_ms() + ttl(answer),
          )),
          running: dict.delete(state.running, target),
          steps: dict.delete(state.steps, target),
        ),
      )
    }
    Stepped(target, step) ->
      case dict.has_key(state.running, target) {
        True ->
          actor.continue(
            State(..state, steps: dict.insert(state.steps, target, step)),
          )
        False -> actor.continue(state)
      }
  }
}

fn probe_cached(
  state: State,
  target: String,
  reply: Subject(String),
  require_ready: Bool,
) -> actor.Next(State, Message) {
  case fresh(state, target) {
    Ok(answer) ->
      case !require_ready || is_ready(answer) {
        True -> {
          process.send(reply, answer)
          actor.continue(state)
        }
        False -> actor.continue(start(state, target, Some(reply)))
      }
    Error(Nil) -> actor.continue(start(state, target, Some(reply)))
  }
}

fn observe_target(
  state: State,
  target: String,
  refresh: Bool,
  reply: Subject(Result(String, Bool)),
) -> actor.Next(State, Message) {
  let state = case refresh {
    True ->
      start(
        State(..state, hosts: dict.delete(state.hosts, target)),
        target,
        None,
      )
    False -> state
  }
  process.send(reply, case fresh(state, target) {
    Ok(answer) -> Ok(answer)
    Error(Nil) -> Error(dict.has_key(state.running, target))
  })
  actor.continue(state)
}

fn fresh(state: State, target: String) -> Result(String, Nil) {
  case dict.get(state.hosts, target) {
    Ok(#(answer, until)) ->
      case until > albedo_clock.monotonic_ms() {
        True -> Ok(answer)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// Join the running probe of `target`, or start one.
fn start(
  state: State,
  target: String,
  waiter: Option(Subject(String)),
) -> State {
  let waiters = option.values([waiter])
  case dict.get(state.running, target) {
    Ok(earlier) ->
      State(
        ..state,
        running: dict.insert(
          state.running,
          target,
          list.append(waiters, earlier),
        ),
      )
    Error(Nil) -> {
      let server = state.self
      let prober = state.prober
      process.spawn_unlinked(fn() {
        let step = fn(step) { process.send(server, Stepped(target, step)) }
        process.send(server, Probed(target, prober(target, step)))
      })
      State(..state, running: dict.insert(state.running, target, waiters))
    }
  }
}

fn ttl(answer: String) -> Int {
  use <- bool.guard(when: is_ready(answer), return: ready_ms)
  failed_ms
}

/// Whether a probe's answer found the host ready.
fn is_ready(answer: String) -> Bool {
  json.parse(answer, decode.at(["state"], decode.string)) == Ok("ready")
}

/// The probe's answer is its last line. A step line before it is passed on
/// to the cache as it arrives.
fn run(target: String, step: fn(String) -> Nil) -> String {
  let stepped = fn(line) {
    case json.parse(line, decode.at(["step"], decode.string)) {
      Ok(name) -> step(name)
      Error(_) -> Nil
    }
  }
  case helper(["probe", target], helper_ms, Some(stepped)) {
    Ok(output) ->
      case
        string.split(output, "\n")
        |> list.filter(fn(line) { line != "" })
        |> list.last
      {
        Ok(answer) -> answer
        Error(Nil) -> failed("albedo_ssh.py answered nothing")
      }
    Error(why) -> failed(why)
  }
}

fn failed(why: String) -> String {
  json.object([
    #("detail", json.string(why)),
    #("state", json.string("unreachable")),
  ])
  |> json.to_string
}

/// One run of `albedo_ssh.py` with `args`: its stdout, or why there is
/// none. Given `Some(on_line)`, each line goes to it as soon as it is
/// complete.
fn helper(
  args: List(String),
  wait_ms: Int,
  on_line: Option(fn(String) -> Nil),
) -> Result(String, String) {
  case python_tree.local_paths() {
    Error(python_tree.Unavailable(why)) -> Error(why)
    Ok(#(python, kernel)) -> {
      let script =
        albedo_file.join(albedo_file.dirname(kernel), "albedo_ssh.py")
      let executable = process_name.python(python, "ssh")
      let opened =
        albedo_ports.start(executable, [
          albedo_ports.Binary,
          albedo_ports.ExitStatus,
          albedo_ports.UseStdio,
          albedo_ports.Hide,
          albedo_ports.Args(["-u", script, ..args]),
          albedo_ports.Env(environment.clean()),
        ])
      use port <- result.try(opened)
      collect(port, [], albedo_clock.monotonic_ms() + wait_ms, on_line, <<>>)
    }
  }
}

/// Reads the port until it exits or `deadline` passes. Without `on_line`
/// nothing is split, so a large one-line answer (a gather) is never copied
/// again per chunk.
fn collect(
  port: Port,
  output: List(BitArray),
  deadline: Int,
  on_line: Option(fn(String) -> Nil),
  partial: BitArray,
) -> Result(String, String) {
  case albedo_ports.next(port, albedo_ports.remaining(deadline)) {
    Ok(albedo_ports.Data(data)) ->
      case on_line {
        None -> collect(port, [data, ..output], deadline, None, partial)
        Some(each) -> {
          let rest = lines(<<partial:bits, data:bits>>, each)
          collect(port, [data, ..output], deadline, on_line, rest)
        }
      }
    Ok(albedo_ports.Exited(0)) ->
      albedo_bytes.utf8(bit_array.concat(list.reverse(output)))
      |> result.replace_error("albedo_ssh.py wrote invalid UTF-8")
    Ok(albedo_ports.Exited(status)) ->
      Error("albedo_ssh.py exited " <> int.to_string(status))
    Ok(_) -> collect(port, output, deadline, on_line, partial)
    Error(Nil) -> {
      albedo_ports.close(port)
      Error("albedo_ssh.py timed out")
    }
  }
}

/// Hands every complete valid UTF-8 line in `bytes` to `each` and answers the
/// unfinished rest.
fn lines(bytes: BitArray, each: fn(String) -> Nil) -> BitArray {
  case list.reverse(binary_split(bytes, <<"\n">>, [Global])) {
    [] -> <<>>
    [rest, ..complete] -> {
      list.each(list.reverse(complete), fn(line) {
        case albedo_bytes.utf8(line) {
          Ok(text) -> each(text)
          Error(Nil) -> Nil
        }
      })
      rest
    }
  }
}

type SplitOption {
  Global
}

@external(erlang, "binary", "split")
fn binary_split(
  bytes: BitArray,
  pattern: BitArray,
  options: List(SplitOption),
) -> List(BitArray)
