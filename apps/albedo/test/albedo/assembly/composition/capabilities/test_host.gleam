//// The capability tests compare these ungated host contexts with the ones
//// the SDK passes to an extension. Each test closes the ledger it starts.

import albedo/kernel
import albedo/kernel/journal
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/sessions/family as core_family
import albedo/records/storage/transcript/transcript_text
import albedo/records/transfer/moves
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_lcm/graph
import albedo_model as types
import albedo_sdk/capabilities
import albedo_sdk/capability.{type Capability}
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/hosts
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/letter
import albedo_sdk/location
import albedo_sdk/peers
import albedo_sdk/retrieval
import albedo_sdk/selection as sdk_selection
import albedo_sdk/session_control
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sdk/worktree as sdk_worktree
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import sqlight

/// The session a bound handle serves. Unusual names, because the running
/// marks `bus_queues` keeps are shared by every test module.
pub const own = "capability-own"

/// Another session, which a handle bound to `own` reads only with the
/// capability its read needs. It sorts after `own`, so a check that reads
/// only the first of several letters misses its letter.
pub const other = "capability-peer"

pub fn fixture(uses: List(Capability)) -> extension.Extension {
  extension.Extension(
    "fixture",
    "fixture",
    [],
    // A dependent of LCM, so it may call LCM's feature reads.
    [extension.FeaturePlugin(graph.owner())],
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

// --- The seeded ledger -------------------------------------------------------

/// The seeded store, each session's LCM parent node, a recorded worktree,
/// and where the contexts' `invalidate` and `tell_refused` report.
pub type World {
  World(
    ledger: store.Store,
    parents: Dict(String, Int),
    worktree: sdk_worktree.Worktree,
    heard: process.Subject(String),
    peers: peers.Peers,
  )
}

fn session(ledger: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        id,
        "/work",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  Nil
}

/// Two sessions, `own` and `other`, each with a user message naming it, an
/// uploaded image, a successful turn, a started kernel cell with a trace,
/// an LCM graph, and letters from the other: a request it was delivered,
/// filed under `group-<session>`, a letter still waiting filed there, and
/// two waiting letters filed under nothing. `other` is `own`'s child, named
/// `scout`, and works in a recorded worktree that `own` runs in.
pub fn start() -> World {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let host = storage.host(ledger)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = journal.initialise(host)
  let assert Ok(_) = mail.initialise(ledger)
  let assert Ok(_) = moves.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let assert Ok(_) = store_fixture.publish_defaults(ledger, ["run"])
  let assert Ok(_) = worktree.initialise(host)
  list.each([own, other], fn(id) { seed_session(ledger, host, id) })
  seed_letters(ledger, own, other)
  seed_letters(ledger, other, own)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,?,'scout',1,0)",
      [sqlight.text(other), sqlight.text(own)],
    )
  let recorded = seed_worktree(ledger, host)
  let parents = seed_graphs(ledger)
  let assert Ok(#(peer_registry, stop_peers)) =
    peers.start(["discord", "honcho"])
  let assert Ok(Nil) = store.stop_before_close(ledger, stop_peers)
  World(ledger, parents, recorded, process.new_subject(), peer_registry)
}

fn seed_session(ledger: store.Store, host: storage.Storage, id: String) -> Nil {
  session(ledger, id)
  let data = case id == own {
    True -> "aGVsbG8="
    False -> "d29ybGQ="
  }
  let assert Ok(image) = types.image("image/png", data, 1, 1, 5)
  let assert Ok(_) =
    conversation.commit(
      ledger,
      id,
      [
        types.User("needle in " <> id),
        types.UserImage("a picture from " <> id, [image]),
      ],
      session_info.Idle,
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO provider_requests(session,seq,kind,profile,provider,model,started_ms,finished_ms,outcome,head_hash,inputs) VALUES(?,2,'turn','p','p','m',0,0,'ok',?,2)",
      [sqlight.text(id), sqlight.text("head-" <> id)],
    )
  let cell = id <> "/cell"
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO cells(id,session,source,status,started) VALUES(?,?,?,'saved',1)",
      [sqlight.text(cell), sqlight.text(id), sqlight.text("print(1)")],
    )
  let assert Ok(_) =
    journal.settle(
      host,
      cell,
      Error(kernel.Detached),
      [
        #(
          cell,
          dynamic.properties([
            #(
              dynamic.string("activities"),
              dynamic.list([dynamic.string("ran in " <> id)]),
            ),
            #(dynamic.string("changes"), dynamic.list([])),
          ]),
        ),
      ],
      None,
    )
  Nil
}

fn seed_letters(ledger: store.Store, id: String, peer: String) -> Nil {
  let post = fn(kind, key) {
    let assert Ok(True) =
      mail.post_input(
        ledger,
        input.Input(
          ..input.note(id, peer, "for " <> id, "for " <> id),
          from: input.Agent(peer, peer),
          kind:,
          key:,
        ),
      )
    Nil
  }
  post(letter.RequestLetter, input.Filed(id <> "-asked", "group-" <> id))
  post(letter.Message, input.Filed(id <> "-waiting", "group-" <> id))
  post(letter.Message, input.Once(id <> "-loose"))
  post(letter.Message, input.Once(id <> "-spare"))
  // Delivered after every letter the session sent back, so it owes a
  // reply.
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE mail SET delivered_at=? WHERE id=?", [
      sqlight.int(9_999_999_999_999),
      sqlight.text(id <> "-asked"),
    ])
  Nil
}

/// Restore the unfiled letter after a probe calls `file_in`.
pub fn unfile_letter(world: World, session: String) -> Nil {
  let assert Ok(_) =
    store_fixture.write(world.ledger, "UPDATE mail SET key=NULL WHERE id=?", [
      sqlight.text(session <> "-loose"),
    ])
  Nil
}

fn seed_worktree(
  ledger: store.Store,
  host: storage.Storage,
) -> sdk_worktree.Worktree {
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO worktrees(id,name,path,workspace,repo,origin,kind,session,created_at) VALUES('repo/wt','wt','/work/wt','/work/wt','/work','/work','git',?,0)",
      [sqlight.text(other)],
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET cwd='/work/wt' WHERE id=?",
      [
        sqlight.text(own),
      ],
    )
  let assert Some(recorded) = worktree.for_workspace(host, "/work/wt")
  recorded
}

fn seed_graphs(ledger: store.Store) -> Dict(String, Int) {
  // LCM's graph of each session: two leaves and a parent above them.
  let lcm =
    extension.session_storage_of(fixture([capability.History]), ledger, own)
  let assert Ok(_) = graph.initialise(lcm)
  list.map([own, other], fn(id) {
    let assert Ok([first, second]) = conversation.load_sources(ledger, id)
    let assert Ok(_) =
      graph.save_leaves(lcm, id, [
        graph.Leaf(
          first.source.seq,
          first.source.seq,
          "first of " <> id,
          False,
          None,
        ),
        graph.Leaf(
          second.source.seq,
          second.source.seq,
          "second of " <> id,
          False,
          None,
        ),
      ])
    let assert Ok(leaves) = graph.frontier(lcm, id)
    let assert Ok(parent) =
      graph.save_parent(lcm, id, leaves, "all " <> id, False, None)
    #(id, parent)
  })
  |> dict.from_list
}

// --- The contexts the host hands extensions ---------------------------------

fn selection_answering() -> sdk_selection.Selection {
  sdk_selection.Selection(
    enabled_by_default: fn(_) { True },
    session_allows: fn(_, _, _) { True },
    raised_caps: fn() { ["model"] },
    raise_cap: fn(_, _) { Ok(Nil) },
  )
}

fn hosts_answering() -> hosts.Hosts {
  hosts.Hosts(
    observe: fn(_, _) { coerce(Nil) },
    exists: fn(_, _) { Ok(True) },
    workspace: fn(_) { Error(location.Unavailable("host")) },
  )
}

pub fn host_context(world: World) -> host.Context {
  host.Context(
    inbox.extension_inbox(),
    mail.letters(),
    own,
    "/work",
    [coerce(1)],
    fn() { Ok(retrieval.Finders([], [])) },
    worktree.capability([], []),
    [coerce(3)],
    fn(_) { Nil },
    fn(_, _, _) { Error("no shell output") },
    fn(_, _, _) { Error("no mail") },
    fn(_, _, _) { Ok(None) },
    fn(_, _) { Ok(None) },
    answering_state(own),
    answering_control,
    fn(_, _) { Ok(host.MediaReceipt("ticket", "image/png", 1, 1, 80)) },
    sdk_kernel.Resources(recorded: fn(_) { Ok(dict.new()) }),
    worktree.origins(),
    world.peers,
    fn(_, _, _) { process.send(world.heard, "invalidate") },
    storage.host(world.ledger),
    fn() { Ok(10_001) },
  )
}

fn answering_state(session: String) -> command.Context {
  command.Context(fn(_) { Ok(command.JsonState(json.null())) }, session, fn() {
    Error(Nil)
  })
}

fn answering_control(
  _: session_control.Op,
) -> Result(session_control.Reply, String) {
  Ok(session_control.RunningState(True))
}

/// A daemon whose capabilities all answer, so a refusal comes from the gate.
pub fn daemon(world: World) -> extension.Daemon {
  extension.Daemon(
    "/tmp",
    inbox.extension_inbox(),
    fn(_, _, _) { Error("host upstream") },
    fixture_models,
    fn(_) { fn(_, _) { [coerce(1)] } },
    fn(_) { fn(_, model) { Some(extension.blank_model(model, "fixture")) } },
    fn(_) { True },
    fn() { Ok([coerce(1)]) },
    fn() { Ok([]) },
    fn() { Ok(retrieval.Finders([], [])) },
    fn(_, _, _) { process.send(world.heard, "invalidate") },
    fn(_, _) { process.send(world.heard, "tell_refused") },
    fn(_) { Ok(Some("host")) },
    answering_state,
    answering_control,
    fn() { Ok(1) },
    answering_jobs(),
    hosts_answering(),
    worktree.origins(),
    fn(_) { Ok(worktree.capability([], [])) },
    fn(_) { dict.from_list([#(own, ["linked"])]) },
    fn() { Error("no agent relay") },
    storage.host(world.ledger),
  )
}

fn answering_jobs() -> sdk_kernel.Jobs {
  sdk_kernel.Jobs(list: fn(_, _) { Ok([]) }, read: fn(_, _, _, _, _) {
    Error(sdk_kernel.Unavailable("host"))
  })
}

fn fixture_models(_: String, _: Option(String)) -> List(String) {
  ["model"]
}

pub fn preparation(world: World) -> extension.Preparation {
  extension.Preparation(
    extension.preparation_owner(process.self()),
    [],
    mail.letters(),
    own,
    "/work",
    fn() { Ok(None) },
    fn() { Ok(1) },
    fn() { Ok(capabilities.unscoped()) },
    fn() { Ok("/work") },
    fn(_) { Ok(#("", [])) },
    hosts_answering(),
    worktree.capability([], []),
    worktree.origins(),
    storage.host(world.ledger),
  )
}

pub fn startup(world: World) -> extension.Startup {
  extension.Startup(
    inbox.extension_inbox(),
    fn(_, _, _) { process.send(world.heard, "invalidate") },
    selection_answering(),
    world.peers,
    storage.host(world.ledger),
    sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    fn(_) { Some([]) },
  )
}

pub fn setup(world: World) -> extension.Setup {
  extension.Setup(inbox.extension_inbox(), storage.host(world.ledger))
}

pub fn bindings(world: World) -> transfer.BindingsContext {
  transfer.BindingsContext(
    [own],
    fn(_) { Some("url") },
    storage.host(world.ledger),
  )
}

pub fn activation(world: World) -> transfer.Activation {
  transfer.Activation(
    [own],
    inbox.extension_inbox(),
    storage.host(world.ledger),
  )
}

pub fn invocation(world: World) -> command.Invocation {
  command.Invocation(
    fn(_) { Ok(command.JsonState(json.null())) },
    own,
    storage.host(world.ledger),
    selection_answering(),
    fn(_, _, _) { process.send(world.heard, "invalidate") },
    fn() { Ok(10_001) },
  )
}

@external(erlang, "gleam_stdlib", "identity")
pub fn coerce(value: a) -> b
