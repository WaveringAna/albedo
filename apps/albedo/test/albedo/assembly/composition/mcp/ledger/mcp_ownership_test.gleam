//// Ownership of MCP clients, connectors and the watcher between allocation
//// and adoption, and teardown of blocked dial and refresh attempts. E2E
//// cannot stop an owner, or a lifecycle step, at these boundaries. Each test
//// drives the real lifecycle against the fake stdio server through the
//// bundle's API, holding it at a callback or at one of its `endpoint.Seams`,
//// and checks that every process and port it allocated ends.

import albedo/assembly/composition/mcp_owner_support.{type Runtime}
import albedo/support/scratch
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/client
import albedo_ext_mcp/host/bundle.{type Bundle}
import albedo_ext_mcp/servers/connection
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/watcher
import albedo_ports/subprocess
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should

/// A monitor on a process or port, taken when the test listed it.
type Resource {
  ProcessResource(pid: Pid, monitor: process.Monitor)
  PortResource(port: Port, monitor: process.Monitor)
}

type Resources =
  List(Resource)

/// The processes monitoring `pid`, without ports or resources.
fn monitored_by(pid: Pid) -> List(Pid) {
  info_terms(pid, "monitored_by") |> list.filter_map(as_pid)
}

fn linked_ports(pid: Pid) -> List(Port) {
  info_terms(pid, "links") |> list.filter_map(as_port)
}

fn has_port(pid: Pid) -> Bool {
  linked_ports(pid) != []
}

/// MCP stdio clients watching `owner`: the monitoring processes that own a
/// port.
fn port_clients(owner: Pid) -> List(Pid) {
  list.filter(monitored_by(owner), has_port)
}

/// A monitor on each process and on every port it links, taken now.
fn resources(pids: List(Pid)) -> Resources {
  list.flat_map(pids, fn(pid) {
    let ports = linked_ports(pid)
    [
      ProcessResource(pid, process.monitor(pid)),
      ..list.map(ports, fn(port) { PortResource(port, monitor_port(port)) })
    ]
  })
}

/// Every resource ends within five seconds, or this panics naming it.
fn assert_down(resources: Resources) -> Nil {
  list.each(resources, fn(resource) {
    let down =
      process.new_selector()
      |> process.select_specific_monitor(resource.monitor, fn(_) { Nil })
      |> process.selector_receive(5000)
    case resource {
      ProcessResource(pid, _) -> {
        assert down == Ok(Nil)
          as { "process survived: " <> string.inspect(pid) }
        assert !process.is_alive(pid)
      }
      PortResource(port, _) -> {
        assert down == Ok(Nil) as { "port survived: " <> string.inspect(port) }
        assert port_info(port) == atom.to_dynamic(atom.create("undefined"))
      }
    }
  })
}

/// The interpreter and script the fake stdio server runs as.
fn fake_server() -> #(String, String) {
  let assert Ok(python) = subprocess.on_path("python3")
  #(python, absname("../../e2e/fake_mcp_server.py"))
}

/// A fresh control directory for the fake server.
fn control_dir() -> String {
  scratch.directory("albedo-mcp-ownership-")
}

fn write_control(dir: String, name: String, contents: String) -> Nil {
  let _ = scratch.write(dir, name, contents)
  Nil
}

fn remove_control(dir: String) -> Nil {
  scratch.cleanup(dir)
}

/// The terms `process_info(Pid, Item)` lists, or none once `pid` has
/// exited and the answer is `undefined`.
fn info_terms(pid: Pid, item: String) -> List(Dynamic) {
  process_info(pid, atom.create(item))
  |> decode.run(decode.at([1], decode.list(decode.dynamic)))
  |> result.unwrap([])
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: atom.Atom) -> Dynamic

/// The term as a pid, when it is one. Gleam has no pid decoder, so this
/// checks with `is_pid` and then retypes the same term.
fn as_pid(term: Dynamic) -> Result(Pid, Nil) {
  case is_pid(term) {
    True -> Ok(retype(term))
    False -> Error(Nil)
  }
}

/// The term as a port, when it is one, checked as `as_pid` checks.
fn as_port(term: Dynamic) -> Result(Port, Nil) {
  case is_port(term) {
    True -> Ok(retype(term))
    False -> Error(Nil)
  }
}

@external(erlang, "erlang", "is_pid")
fn is_pid(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_port")
fn is_port(term: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn retype(term: Dynamic) -> a

fn monitor_port(port: Port) -> process.Monitor {
  erlang_monitor(atom.create("port"), port)
}

@external(erlang, "erlang", "monitor")
fn erlang_monitor(kind: atom.Atom, port: Port) -> process.Monitor

@external(erlang, "erlang", "port_info")
fn port_info(port: Port) -> Dynamic

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

// Fixtures.

/// The editor overlay of fake stdio servers named `names`, each reading the
/// control directory `control` when given.
fn overlay(names: List(String), control: Option(String)) -> String {
  let #(python, script) = fake_server()
  let env = case control {
    Some(dir) -> [
      json.object([
        #("name", json.string("FAKE_MCP_CONTROL")),
        #("value", json.string(dir)),
      ]),
    ]
    None -> []
  }
  json.array(names, fn(name) {
    json.object([
      #("name", json.string(name)),
      #("command", json.string(python)),
      #("args", json.array([script], json.string)),
      #("env", json.preprocessed_array(env)),
    ])
  })
  |> json.to_string
}

/// A configured stdio server running the fake, for clients opened outside
/// any bundle.
fn server_config() -> dynamic.Dynamic {
  let #(python, script) = fake_server()
  dynamic.properties([
    #(dynamic.string("type"), dynamic.string("stdio")),
    #(dynamic.string("command"), dynamic.string(python)),
    #(dynamic.string("args"), dynamic.list([dynamic.string(script)])),
    #(dynamic.string("startupTimeoutMs"), dynamic.int(5000)),
    #(dynamic.string("callTimeoutMs"), dynamic.int(5000)),
  ])
}

fn no_secrets() -> dynamic.Dynamic {
  dynamic.properties([])
}

fn never_saved(_name: String, _fingerprint: String) -> Option(BitArray) {
  None
}

/// A saved catalogue no fake server matches, so a check dial saves.
fn stale_catalogue(_name: String, _fingerprint: String) -> Option(BitArray) {
  Some(catalogue.encode(#([], catalogue.Summary("", [], [], [], []))))
}

/// A callback or seam this test holds: the process it runs in, what that
/// process owned then, and the gate that lets it continue.
type Held {
  Held(process: Pid, label: String, clients: List(Pid), gate: Subject(Nil))
}

/// Holds the calling process at `label` until the test opens the gate.
fn hold(at: Subject(Held), label: String, clients: List(Pid)) -> Nil {
  let gate = process.new_subject()
  process.send(at, Held(process.self(), label, clients, gate))
  process.receive_forever(gate)
}

fn held(at: Subject(Held), label: String) -> Held {
  let assert Ok(held) = process.receive(at, 15_000)
  held.label |> should.equal(label)
  held
}

fn release(held: Held) -> Nil {
  process.send(held.gate, Nil)
}

/// A catalogue save that holds its process, reporting the stdio clients
/// watching that process. `after` hears from a save released afterwards.
fn held_save(
  at: Subject(Held),
  after: Subject(Pid),
) -> fn(String, String, BitArray) -> Nil {
  fn(name, _, _) {
    hold(at, name, port_clients(process.self()))
    process.send(after, process.self())
  }
}

type Preparer {
  Preparer(
    pid: Pid,
    monitor: process.Monitor,
    result: Subject(#(Result(Bundle, String), Subject(Nil))),
  )
}

/// A preparer process that runs `prepare` with its own preparation owner,
/// reports the result, and stays until told to finish.
fn start_preparer(
  runtime: Runtime,
  prepare: fn(extension.PreparationOwner) -> Result(Bundle, String),
) -> Preparer {
  let result = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let prepared = prepare(extension.preparation_owner(runtime.pid))
      let finish = process.new_subject()
      process.send(result, #(prepared, finish))
      process.receive_forever(finish)
    })
  Preparer(pid, process.monitor(pid), result)
}

fn prepared(preparer: Preparer) -> #(Result(Bundle, String), Subject(Nil)) {
  let assert Ok(prepared) = process.receive(preparer.result, 15_000)
  prepared
}

fn finish(preparer: Preparer, finish: Subject(Nil)) -> Nil {
  process.send(finish, Nil)
  let _ = mcp_owner_support.down(preparer.monitor)
  Nil
}

fn cleanup(preparer: Preparer, runtime: Runtime) -> Nil {
  mcp_owner_support.kill_wait(preparer.pid)
  mcp_owner_support.kill_wait(runtime.pid)
}

/// The connectors' and watcher's processes.
fn worker_pids(closer: bundle.Closer) -> List(Pid) {
  let #(links, watching) = bundle.workers(closer)
  [
    worker.pid(watcher.handle(watching)),
    ..list.map(links, fn(link) { worker.pid(connection.handle(link)) })
  ]
}

fn only_link(closer: bundle.Closer) -> connection.Link {
  let assert #([link], _) = bundle.workers(closer)
  link
}

fn quiet(subject: Subject(value), wait: Int) -> Nil {
  process.receive(subject, wait) |> should.equal(Error(Nil))
}

// Cached preparation.

/// A cached bundle returns without opening a transport, and close stops
/// every unadopted connector and the watcher.
pub fn cached_bundle_is_ready_before_transports_open_test() -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let servers = overlay(["a", "b"], None)
  let assert Ok(catalogues) = bundle.probe_overlay(servers, "")
  let lookup = fn(name, fingerprint) {
    list.find(catalogues, fn(saved) {
      saved.0 == name && saved.1 == fingerprint
    })
    |> option.from_result
    |> option.map(fn(saved) { saved.2 })
  }
  let assert Ok(prepared) =
    bundle.prepare_overlay(
      servers,
      "",
      30_000,
      lookup,
      fn(_, _, _) { panic as "a cached bundle saved a catalogue" },
      fn(_, _) { Nil },
      extension.preparation_owner(runtime.pid),
      None,
    )
  let closer = bundle.closer(prepared)
  let workers = worker_pids(closer)
  list.length(workers) |> should.equal(3)
  list.any(workers, has_port) |> should.be_false
  let allocated = resources(workers)
  bundle.close(closer)
  assert_down(allocated)
  bundle.close(closer)
  mcp_owner_support.kill_wait(runtime.pid)
}

// Cold preparation.

/// A save that crashes after the second cold client starts closes both
/// clients, including the earlier one no connector holds yet, while both
/// owners still live, so owner death cannot stand in for that cleanup.
pub fn failed_cold_cache_save_closes_the_entire_partial_bundle_test() -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay(
        overlay(["a", "b"], None),
        "",
        30_000,
        never_saved,
        fn(name, _, _) {
          case name {
            "b" -> {
              hold(at, name, port_clients(process.self()))
              panic as "the catalogue save failed"
            }
            _ -> Nil
          }
        },
        fn(_, _) { Nil },
        owner,
        None,
      )
    })
  let saving = held(at, "b")
  list.length(saving.clients) |> should.equal(2)
  let clients = resources(saving.clients)
  release(saving)
  let assert #(Error(_), _) = prepared(preparer)
  process.is_alive(preparer.pid) |> should.be_true
  process.is_alive(runtime.pid) |> should.be_true
  assert_down(clients)
  cleanup(preparer, runtime)
}

type Cold {
  BetweenClients
  DuringSave
  RuntimeDuringSave
  BeforeAdoption
  RuntimeBefore
  RuntimeAfter
}

/// Cold clients watch both owners until their connectors hold them, and
/// unadopted connectors and the watcher end with either owner. Business
/// queued before adoption waits for the runtime, which alone may adopt.
pub fn cold_clients_and_adopted_connectors_close_their_stdio_ports_test() -> Nil {
  list.each(
    [
      BetweenClients,
      DuringSave,
      RuntimeDuringSave,
      BeforeAdoption,
      RuntimeBefore,
      RuntimeAfter,
    ],
    cold,
  )
}

fn cold(mode: Cold) -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let after = process.new_subject()
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay(
        overlay(["a", "b"], None),
        "",
        30_000,
        never_saved,
        held_save(at, after),
        fn(_, _) { Nil },
        owner,
        None,
      )
    })
  let first = held(at, "a")
  list.length(first.clients) |> should.equal(1)
  case mode {
    BetweenClients -> {
      let clients = resources(first.clients)
      mcp_owner_support.kill_wait(preparer.pid)
      assert_down(clients)
    }
    _ -> {
      release(first)
      let second = held(at, "b")
      list.length(second.clients) |> should.equal(2)
      let clients = resources(second.clients)
      case mode {
        DuringSave -> {
          mcp_owner_support.kill_wait(preparer.pid)
          assert_down(clients)
        }
        RuntimeDuringSave -> {
          mcp_owner_support.kill_wait(runtime.pid)
          assert_down(clients)
          process.is_alive(preparer.pid) |> should.be_true
        }
        _ -> {
          check_cold_adoption(mode, second, preparer, runtime, clients)
        }
      }
    }
  }
  cleanup(preparer, runtime)
}

fn check_cold_adoption(
  mode: Cold,
  second: Held,
  preparer: Preparer,
  runtime: Runtime,
  clients: Resources,
) -> Nil {
  release(second)
  let assert #(Ok(prepared), finished) = prepared(preparer)
  let closer = bundle.closer(prepared)
  let workers = worker_pids(closer)
  let allocated = resources(workers)
  let #(_, watching) = bundle.workers(closer)
  let refreshed = process.new_subject()
  watcher.report(watching, "a")
  watcher.observe(watcher.observer(watching), True, fn(_) {
    process.send(refreshed, Nil)
  })
  // Refused, and answered only after the queued business, which
  // must still wait for the runtime.
  worker.adopt_handle(watcher.handle(watching)) |> should.be_error
  quiet(refreshed, 0)
  case mode {
    RuntimeBefore -> mcp_owner_support.kill_wait(runtime.pid)
    BeforeAdoption -> {
      bundle.adopt(closer) |> should.be_error
      finish(preparer, finished)
    }
    _ -> {
      mcp_owner_support.on_runtime(runtime, fn() { bundle.adopt(closer) })
      |> should.equal(Ok(Nil))
      process.receive(refreshed, 5000) |> should.equal(Ok(Nil))
      mcp_owner_support.on_runtime(runtime, fn() { bundle.adopt(closer) })
      |> should.equal(Ok(Nil))
      finish(preparer, finished)
      // Adopted workers no longer watch the preparer.
      mcp_owner_support.on_runtime(runtime, fn() { bundle.adopt(closer) })
      |> should.equal(Ok(Nil))
      list.all(workers, process.is_alive) |> should.be_true
      mcp_owner_support.kill_wait(runtime.pid)
    }
  }
  assert_down(allocated)
  assert_down(clients)
  bundle.close(closer)
  bundle.close(closer)
}

type Owner {
  ThePreparer
  TheRuntime
}

/// Killing either owner while the second cold client discovers ends both
/// cold clients.
pub fn owner_death_during_cold_discovery_closes_cold_clients_test() -> Nil {
  list.each([ThePreparer, TheRuntime], interrupted_discovery)
}

fn interrupted_discovery(owner: Owner) -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let seams =
    endpoint.Seams(..endpoint.seams(), discover: fn(server) {
      hold(at, "discover", [endpoint.pid(server)])
      endpoint.discover(server)
    })
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay_with(
        seams,
        overlay(["a", "b"], None),
        "",
        30_000,
        never_saved,
        fn(_, _, _) { Nil },
        owner,
        None,
      )
    })
  let first = held(at, "discover")
  first.process |> should.equal(preparer.pid)
  release(first)
  let second = held(at, "discover")
  let clients = resources(list.append(first.clients, second.clients))
  case owner {
    ThePreparer -> mcp_owner_support.kill_wait(preparer.pid)
    TheRuntime -> mcp_owner_support.kill_wait(runtime.pid)
  }
  assert_down(clients)
  case owner {
    TheRuntime -> process.is_alive(preparer.pid) |> should.be_true
    ThePreparer -> Nil
  }
  cleanup(preparer, runtime)
}

type Linking {
  First
  Second
  TransferFailure
}

/// While connectors start, the watcher and each started connector watch the
/// preparer and end with it, as do the cold clients. A connector that fails
/// to start closes the started ones and the clients still waiting, with
/// both owners alive.
pub fn interrupted_connector_handoff_closes_the_partial_bundle_test() -> Nil {
  list.each([First, Second, TransferFailure], interrupted_links)
}

fn interrupted_links(stage: Linking) -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let cold = process.new_subject()
  let seams =
    endpoint.Seams(..endpoint.seams(), before_link: fn(name) {
      hold(at, name, [])
      case stage, name {
        TransferFailure, "b" -> panic as "the connector did not start"
        _, _ -> Nil
      }
    })
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay_with(
        seams,
        overlay(["a", "b"], None),
        "",
        30_000,
        never_saved,
        fn(_, _, _) { process.send(cold, port_clients(process.self())) },
        owner,
        None,
      )
    })
  let assert Ok([_]) = process.receive(cold, 15_000)
  let assert Ok(clients) = process.receive(cold, 15_000)
  list.length(clients) |> should.equal(2)
  let client_resources = resources(clients)
  let linking_a = held(at, "a")
  let linking_b = case stage {
    First -> None
    _ -> {
      release(linking_a)
      Some(held(at, "b"))
    }
  }
  // The watcher, and connector a once it started.
  let me = process.self()
  let workers =
    monitored_by(preparer.pid)
    |> list.filter(fn(pid) { pid != me && !list.contains(clients, pid) })
  list.length(workers)
  |> should.equal(case linking_b {
    None -> 1
    Some(_) -> 2
  })
  let worker_resources = resources(workers)
  case stage, linking_b {
    TransferFailure, Some(linking_b) -> {
      release(linking_b)
      let assert #(Error(_), _) = prepared(preparer)
      process.is_alive(preparer.pid) |> should.be_true
      process.is_alive(runtime.pid) |> should.be_true
    }
    _, _ -> mcp_owner_support.kill_wait(preparer.pid)
  }
  assert_down(worker_resources)
  assert_down(client_resources)
  cleanup(preparer, runtime)
}

// Dial and refresh attempts.

type Attempt {
  DialCrash
  CloseDial
  StaleResult
  LateResult
  CloseRefresh
  OwnerClose
}

/// A blocked dial or refresh attempt ends with its connector, its client
/// with it, and its callback never resumes. A dial worker that dies
/// answers its waiters; a dial result for no current attempt closes its
/// client.
pub fn failed_dial_and_close_settle_waiters_and_stop_callbacks_test() -> Nil {
  list.each(
    [DialCrash, CloseDial, StaleResult, LateResult, CloseRefresh, OwnerClose],
    attempt,
  )
}

fn attempt(mode: Attempt) -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let after = process.new_subject()
  let refreshing = mode == CloseRefresh || mode == OwnerClose
  let control = control_dir()
  let #(preparer, closer, link, connector) =
    prepare_attempt(runtime, at, after, refreshing, control)
  // A check dial, or the refresh, is held saving in its worker.
  let saving = held(at, "a")
  let worker = saving.process
  worker |> should.not_equal(connector)
  let worker_resources = resources([worker])
  let clients =
    list.unique(list.append(port_clients(connector), port_clients(worker)))
  list.length(clients) |> should.equal(1)
  let client_resources = resources(clients)
  let connector_monitor = process.monitor(connector)
  let survivors = case mode {
    DialCrash -> {
      let reply = process.new_subject()
      process.send(connection.inbox(link), connection.Request(reply))
      // A refused adoption is answered after the queued request.
      worker.adopt_handle(connection.handle(link)) |> should.be_error
      mcp_owner_support.kill_wait(worker)
      process.receive(reply, 5000) |> should.equal(Ok(connection.Unavailable))
      assert_down(client_resources)
      process.is_alive(connector) |> should.be_true
      let assert connection.Available(fresh) = connection.request(link)
      let assert Ok(_) = client.request(fresh.client, "tools/list", "{}", 5000)
      let fresh_resources = resources([endpoint.pid(fresh)])
      bundle.close(closer)
      Some(fresh_resources)
    }
    StaleResult -> {
      let assert Ok(stale) =
        endpoint.open(
          "a",
          server_config(),
          no_secrets(),
          endpoint.Owner(process.self()),
          None,
        )
      let stale_resources = resources([endpoint.pid(stale)])
      process.send(
        connection.inbox(link),
        connection.Dialled(
          reference.new(),
          connection.Opened(stale, None),
          process.new_subject(),
        ),
      )
      assert_down(stale_resources)
      bundle.close(closer)
      None
    }
    LateResult -> {
      let assert Ok(late) =
        endpoint.open(
          "a",
          server_config(),
          no_secrets(),
          endpoint.Owner(connector),
          None,
        )
      let late_resources = resources([endpoint.pid(late)])
      worker.stop(connection.handle(link))
      process.send(
        connection.inbox(link),
        connection.Dialled(
          reference.new(),
          connection.Opened(late, None),
          process.new_subject(),
        ),
      )
      // Owned by the connector, it must not outlive it.
      Some(late_resources)
    }
    OwnerClose -> {
      mcp_owner_support.kill_wait(runtime.pid)
      None
    }
    CloseDial | CloseRefresh -> {
      bundle.close(closer)
      None
    }
  }
  let _ = mcp_owner_support.down(connector_monitor)
  option.map(survivors, assert_down)
  assert_down(worker_resources)
  case mode {
    DialCrash | StaleResult -> Nil
    _ -> assert_down(client_resources)
  }
  release(saving)
  quiet(after, 100)
  bundle.close(closer)
  remove_control(control)
  cleanup(preparer, runtime)
}

fn prepare_attempt(
  runtime: Runtime,
  at: Subject(Held),
  after: Subject(Pid),
  refreshing: Bool,
  control: String,
) -> #(Preparer, bundle.Closer, connection.Link, Pid) {
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay(
        overlay(["a"], Some(control)),
        "",
        30_000,
        case refreshing {
          True -> never_saved
          False -> stale_catalogue
        },
        held_save(at, after),
        fn(_, _) { Nil },
        owner,
        None,
      )
    })
  case refreshing {
    True -> {
      // The cold save completes in the preparer.
      release(held(at, "a"))
      process.receive(after, 5000) |> should.equal(Ok(preparer.pid))
    }
    False -> Nil
  }
  let assert #(Ok(prepared), _) = prepared(preparer)
  let closer = bundle.closer(prepared)
  let link = only_link(closer)
  let connector = worker.pid(connection.handle(link))
  mcp_owner_support.on_runtime(runtime, fn() { bundle.adopt(closer) })
  |> should.equal(Ok(Nil))
  case refreshing {
    False -> Nil
    True -> {
      // Refresh discovers a changed catalogue and blocks saving it.
      let assert connection.Available(server) = connection.request(link)
      write_control(
        control,
        "tools",
        "[{\"name\": \"other\", \"description\": \"Another tool\", \"inputSchema\": {\"type\": \"object\"}}]",
      )
      process.send(
        connection.inbox(link),
        connection.ListChanged(endpoint.pid(server)),
      )
    }
  }
  #(preparer, closer, link, connector)
}

/// A discovery refused for want of a sign-in reaches the caller: `connect`
/// returns that refusal after closing the client it opened, and a check
/// dial answers the call waiting on it with NeedsSignIn, not Unavailable.
pub fn a_discovery_sign_in_refusal_reaches_the_caller_test() -> Nil {
  let opened = process.new_subject()
  let refusing =
    endpoint.Seams(..endpoint.seams(), discover: fn(server) {
      process.send(opened, endpoint.pid(server))
      Error(endpoint.SignIn("sign in again"))
    })
  endpoint.connect(
    "a",
    server_config(),
    no_secrets(),
    endpoint.Owner(process.self()),
    None,
    refusing,
  )
  |> should.equal(Error(endpoint.SignIn("sign in again")))
  let assert Ok(client_pid) = process.receive(opened, 5000)
  assert_down(resources([client_pid]))

  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let seams =
    endpoint.Seams(..endpoint.seams(), discover: fn(server) {
      hold(at, "discover", [endpoint.pid(server)])
      Error(endpoint.SignIn("sign in again"))
    })
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay_with(
        seams,
        overlay(["a"], None),
        "",
        30_000,
        stale_catalogue,
        fn(_, _, _) { Nil },
        owner,
        None,
      )
    })
  let assert #(Ok(prepared), _) = prepared(preparer)
  let closer = bundle.closer(prepared)
  let link = only_link(closer)
  mcp_owner_support.on_runtime(runtime, fn() { bundle.adopt(closer) })
  |> should.equal(Ok(Nil))
  let discovering = held(at, "discover")
  let reply = process.new_subject()
  process.send(connection.inbox(link), connection.Request(reply))
  // A refused adoption is answered after the queued request.
  worker.adopt_handle(connection.handle(link)) |> should.be_error
  release(discovering)
  process.receive(reply, 5000)
  |> should.equal(Ok(connection.NeedsSignIn("sign in again")))
  bundle.close(closer)
  cleanup(preparer, runtime)
}

type Transfer {
  Accepted
  Rejected
  Exception
  Uncertain
}

/// A dial attempt keeps its client until the connector owns it. A transfer
/// refused, crashed, or unconfirmed closes the client and leaves the
/// waiting call unavailable; only an accepted one answers it.
pub fn dial_waiters_hear_only_after_client_transfer_test() -> Nil {
  list.each([Accepted, Rejected, Exception, Uncertain], transfer_attempt)
}

fn transfer_attempt(mode: Transfer) -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let at = process.new_subject()
  let seams = transfer_seams(mode, at)
  let preparer =
    start_preparer(runtime, fn(owner) {
      bundle.prepare_overlay_with(
        seams,
        overlay(["a"], None),
        "",
        30_000,
        stale_catalogue,
        fn(_, _, _) { Nil },
        owner,
        None,
      )
    })
  let assert #(Ok(prepared), _) = prepared(preparer)
  let closer = bundle.closer(prepared)
  let link = only_link(closer)
  mcp_owner_support.on_runtime(runtime, fn() { bundle.adopt(closer) })
  |> should.equal(Ok(Nil))
  let discovering = held(at, "discover")
  let worker = discovering.process
  let assert [client_pid] = discovering.clients
  let worker_resources = resources([worker])
  let client_resources = resources([client_pid])
  let reply = process.new_subject()
  process.send(connection.inbox(link), connection.Request(reply))
  worker.adopt_handle(connection.handle(link)) |> should.be_error
  release(discovering)
  let transferring = held(at, "transfer")
  process.is_alive(worker) |> should.be_true
  process.is_alive(client_pid) |> should.be_true
  quiet(reply, 0)
  release(transferring)
  let assert Ok(answer) = process.receive(reply, 5000)
  case mode {
    Accepted -> {
      let assert connection.Available(server) = answer
      endpoint.pid(server) |> should.equal(client_pid)
      assert_down(worker_resources)
      process.is_alive(client_pid) |> should.be_true
      let assert Ok(_) = client.request(server.client, "tools/list", "{}", 5000)
      bundle.close(closer)
      assert_down(client_resources)
    }
    _ -> {
      answer |> should.equal(connection.Unavailable)
      assert_down(worker_resources)
      assert_down(client_resources)
      bundle.close(closer)
    }
  }
  cleanup(preparer, runtime)
}

fn transfer_seams(mode: Transfer, at: Subject(Held)) -> endpoint.Seams {
  endpoint.Seams(
    ..endpoint.seams(),
    discover: fn(server) {
      hold(at, "discover", [endpoint.pid(server)])
      endpoint.discover(server)
    },
    transfer: fn(connection, owner) {
      hold(at, "transfer", [])
      case mode {
        Accepted -> client.transfer(connection, owner)
        Rejected -> Error(Nil)
        Exception -> {
          let assert Ok(Nil) = client.transfer(connection, owner)
          panic as "the transfer reply failed"
        }
        Uncertain -> {
          let assert Ok(Nil) = client.transfer(connection, owner)
          Error(Nil)
        }
      }
    },
  )
}
