//// Owners for the MCP lifecycle tests: a runtime process that runs jobs
//// the test hands it, so adoption comes from the real runtime, and waits for
//// a process's end. Also the context the daemon hands MCP routes, and the
//// editor extension prepared as the daemon prepares it.

import albedo/assembly/composition/selection
import albedo/kernel/resources
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/sessions/family as daemon_family
import albedo/runtime/services/command_state
import albedo/runtime/services/core_store
import albedo/runtime/services/session_control
import albedo/support/store_fixture
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_ext_mcp
import albedo_ports/subprocess
import albedo_sdk/capabilities
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/kernel
import albedo_sdk/peers
import albedo_sdk/storage
import albedo_sdk/store
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Runtime {
  Runtime(pid: Pid, jobs: Subject(fn() -> Nil))
}

pub fn start_runtime() -> Runtime {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let jobs = process.new_subject()
      process.send(ready, jobs)
      serve(jobs)
    })
  let assert Ok(jobs) = process.receive(ready, 5000)
  Runtime(pid, jobs)
}

fn serve(jobs: Subject(fn() -> Nil)) -> Nil {
  let job = process.receive_forever(jobs)
  job()
  serve(jobs)
}

/// Runs `job` in the runtime process and answers its value.
pub fn on_runtime(runtime: Runtime, job: fn() -> value) -> value {
  let reply = process.new_subject()
  process.send(runtime.jobs, fn() { process.send(reply, job()) })
  let assert Ok(value) = process.receive(reply, 15_000)
  value
}

/// Waits up to ten seconds for the monitored process to end, answering its
/// exit reason.
pub fn down(monitor: process.Monitor) -> process.ExitReason {
  let assert Ok(reason) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      case down {
        process.ProcessDown(reason:, ..) -> reason
        process.PortDown(reason:, ..) -> reason
      }
    })
    |> process.selector_receive(10_000)
  reason
}

/// Kills `pid` and waits for it to end. A process already gone returns.
pub fn kill_wait(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _ = down(monitor)
  Nil
}

/// The context the daemon hands an extension's routes, with everything these
/// tests do not exercise left inert.
pub fn route_context(
  ledger: store.Store,
  scope: storage.Storage,
  owner: String,
) -> host.Context {
  host.Context(
    inbox.extension_inbox(),
    mail.letters(),
    owner,
    "/tmp",
    [],
    fn() { Error("unused") },
    worktree.capability([], []),
    [],
    fn(_) { Nil },
    fn(_, _, _) { Error("no shell output") },
    fn(_, _, _) { Error("no mail") },
    fn(_, _, _) { Ok(None) },
    daemon_family.correspondents(ledger),
    command_state.context(owner),
    session_control.call,
    fn(_, _) { Error("no cell media") },
    resources.capability(),
    worktree.origins(),
    peers.empty(),
    fn(_, _, _) { Nil },
    scope,
    fn() { Error(Nil) },
  )
}

/// The editor's server `name`: the fake stdio server with `control` as its
/// control directory.
pub fn fake_editor_server(
  name: String,
  control: String,
) -> editor_mcp.McpServer {
  let assert Ok(python) = subprocess.on_path("python3")
  editor_mcp.McpServer(name, python, [absname("../../e2e/fake_mcp_server.py")], [
    editor_mcp.EnvVariable("FAKE_MCP_CONTROL", control),
  ])
}

/// The editor extension's contribution to session `caller` over `overlay`,
/// prepared as the daemon prepares it: installed, so its startup runs behind
/// the capability gate, then prepared and adopted. Each frame it posts to a
/// kernel goes to `frames` as the session, the frame's name, and its payload
/// text. Also the context its routes are handed. Its `close` closes the
/// ledger too.
pub fn prepare_editor(
  overlay: editor_mcp.Overlay,
  frames: Subject(#(String, String, String)),
) -> #(extension.Managed, host.Context) {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let events =
    kernel.Events(post: fn(session, name, payload) {
      process.send(frames, #(session, name, json.to_string(payload)))
      Ok(Nil)
    })
  let #(prepared, scope) =
    prepared_editor(ledger, "caller", Some(overlay), events, None)
  let assert Some(managed) = prepared
  let close = fn() {
    managed.close()
    let assert Ok(Nil) = store.close(ledger)
    Nil
  }
  #(
    extension.Managed(..managed, close:),
    route_context(ledger, scope, "caller"),
  )
}

/// What the editor extension prepares for `session` in `ledger` while its
/// editor supplies `overlay` and the daemon's defaults are `defaults`,
/// adopted: None when it prepares nothing.
pub fn prepare_editor_for(
  ledger: store.Store,
  session: String,
  overlay: Option(editor_mcp.Overlay),
  defaults: List(String),
) -> Option(extension.Managed) {
  prepared_editor(
    ledger,
    session,
    overlay,
    kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    Some(defaults),
  ).0
}

/// What the configured extension prepares for `session` in `ledger` with
/// the servers the daemon's settings hold and `defaults`, adopted: None when
/// it prepares nothing.
pub fn prepare_configured_for(
  ledger: store.Store,
  session: String,
  defaults: List(String),
) -> Option(extension.Managed) {
  prepared(
    albedo_ext_mcp.configured_extension(),
    ledger,
    session,
    None,
    kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    Some(defaults),
  ).0
}

fn prepared_editor(
  ledger: store.Store,
  session: String,
  overlay: Option(editor_mcp.Overlay),
  events: kernel.Events,
  defaults: Option(List(String)),
) -> #(Option(extension.Managed), storage.Storage) {
  prepared(
    albedo_ext_mcp.editor_extension(),
    ledger,
    session,
    overlay,
    events,
    defaults,
  )
}

/// `defaults` replace the ones installing `installing` alone publishes.
fn prepared(
  installing: extension.Extension,
  ledger: store.Store,
  session: String,
  overlay: Option(editor_mcp.Overlay),
  events: kernel.Events,
  defaults: Option(List(String)),
) -> #(Option(extension.Managed), storage.Storage) {
  let assert Ok(#([installed], [])) =
    extension.install(
      [installing],
      [installing.name],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        selection.capability([installing], [installing.name]),
        peers.empty(),
        extension.unscoped(ledger),
        events,
        editor_mcp.no_servers(),
      ),
    )
  let assert Ok(prepare) =
    list.find_map(installed.plugins, fn(plugin) {
      case plugin {
        extension.OwnedManagedPlugin(prepare:) -> Ok(prepare)
        _ -> Error(Nil)
      }
    })
  option.map(defaults, fn(defaults) {
    let assert Ok(Nil) = store_fixture.publish_defaults(ledger, defaults)
  })
  let scope = extension.session_storage_of(installed, ledger, session)
  let preparation =
    extension.Preparation(
      extension.preparation_owner(process.self()),
      [],
      mail.letters(),
      session,
      "/tmp",
      fn() { Ok(overlay) },
      fn() { Error(Nil) },
      fn() { Ok(capabilities.unscoped()) },
      fn() { Ok("/tmp") },
      fn(_) { Ok(#("", [])) },
      locations.capability(),
      worktree.capability([], []),
      worktree.origins(),
      scope,
    )
  let assert Ok(prepared) =
    prepare(extension.gate_preparation(preparation, installed))
  let managed =
    option.map(prepared, fn(owned) {
      let managed = extension.owned_value(owned)
      let assert Ok(Nil) = managed.adopt()
      managed
    })
  #(managed, scope)
}

@external(erlang, "filename", "absname")
fn absname(path: String) -> String
