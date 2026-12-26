//// The host passes an extension only the capabilities it declares in
//// `uses`. A gate that let an undeclared capability through, or refused a
//// declared one, would make the declaration meaningless or break the
//// extension. No daemon scenario reaches the gate: every shipped extension
//// declares what it uses, so only a fixture extension can be refused.
////
//// One table, written by hand from robot-docs/extensions.md ("Extension
//// capabilities"), lists every host call with the capabilities it needs:
//// each capability-carrying context field, each SDK function that checks
//// the caller's handle, each `command.StateOp` through
//// `Daemon.session_state`, a shared library's feature reads, and the
//// family and session reads that stay plain. It never reads
//// `capability.fields` or `capability.functions` for an expectation. Each
//// call runs for every capability left out of an otherwise complete `uses`,
//// for exactly what it needs, and for nothing, through a handle bound to the
//// session it reads, one bound to another session, an unbound handle, and a
//// host handle. `every_host_call_is_classified_test` fails when the SDK grows
//// a call the table has no row for.

import albedo/composition/composition
import albedo/composition/selection
import albedo/history/conversation
import albedo/kernel
import albedo/kernel/base
import albedo/kernel/journal
import albedo/kernel/resources
import albedo/observation/bus_queues
import albedo/session/family as core_family
import albedo/session/inbox
import albedo/storage/core_store
import albedo/storage/mail
import albedo/storage/transcript_text
import albedo/support/store_fixture
import albedo/transfer/moves
import albedo/workspace/worktree
import albedo_bytes/digest
import albedo_lcm/graph
import albedo_model as types
import albedo_property
import albedo_sdk/capabilities
import albedo_sdk/capability.{type Capability}
import albedo_sdk/command
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/family
import albedo_sdk/history
import albedo_sdk/host
import albedo_sdk/hosts
import albedo_sdk/images as sdk_images
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/letter
import albedo_sdk/location
import albedo_sdk/mail as sdk_mail
import albedo_sdk/peers
import albedo_sdk/profiles
import albedo_sdk/request_history as requests
import albedo_sdk/retrieval
import albedo_sdk/search
import albedo_sdk/selection as sdk_selection
import albedo_sdk/session_control
import albedo_sdk/session_info
import albedo_sdk/session_prompts
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/trace_source
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import albedo_sdk/transfer
import albedo_sdk/worktree as sdk_worktree
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist
import sqlight

/// The session a bound handle serves. Unusual names, because the running
/// marks `bus_queues` keeps are shared by every test module.
const own = "capability-own"

/// Another session, which a handle bound to `own` reads only with the
/// capability its read needs. It sorts after `own`, so a check that reads
/// only the first of several letters misses its letter.
const other = "capability-peer"

/// Every capability, in the order `capability.Capability` declares them.
const every = [
  capability.Inbox,
  capability.Mail,
  capability.SessionControl,
  capability.SessionState,
  capability.Sessions,
  capability.History,
  capability.Correspondence,
  capability.Remote,
  capability.Intake,
  capability.Hosts,
  capability.ShellOutput,
  capability.Upstream,
  capability.Models,
  capability.Providers,
  capability.Worktrees,
  capability.Invalidate,
  capability.EditorOverlay,
  capability.Selection,
  capability.KernelJobs,
  capability.KernelEvents,
  capability.KernelResources,
  capability.CellMedia,
]

/// The position of `capability` in `every`. No catch-all, so a new
/// capability fails to compile here until the table knows it.
fn position(capability: Capability) -> Int {
  case capability {
    capability.Inbox -> 0
    capability.Mail -> 1
    capability.SessionControl -> 2
    capability.SessionState -> 3
    capability.Sessions -> 4
    capability.History -> 5
    capability.Correspondence -> 6
    capability.Remote -> 7
    capability.Intake -> 8
    capability.Hosts -> 9
    capability.ShellOutput -> 10
    capability.Upstream -> 11
    capability.Models -> 12
    capability.Providers -> 13
    capability.Worktrees -> 14
    capability.Invalidate -> 15
    capability.EditorOverlay -> 16
    capability.Selection -> 17
    capability.KernelJobs -> 18
    capability.KernelEvents -> 19
    capability.KernelResources -> 20
    capability.CellMedia -> 21
  }
}

/// What a call answered: the host's value, or the gate's stand-in. A
/// stand-in that answers an error names the capability it refused; one that
/// answers an empty list or does nothing names none, `Refused("")`.
type Outcome {
  Allowed
  Refused(String)
}

fn outcome(answer: Result(a, String)) -> Outcome {
  case answer {
    Error("fixture does not declare " <> capability) -> Refused(capability)
    _ -> Allowed
  }
}

/// A call that answers an `Option`, and `None` when refused.
fn some(answer: Option(a)) -> Outcome {
  present(option.is_some(answer))
}

fn in_connection(
  handle: storage.Storage,
  read: fn(sqlight.Connection) -> Result(a, String),
) -> Outcome {
  outcome(storage.query(handle, read))
}

/// A call whose stand-in answers no error: the host's answer is non-empty.
fn present(answered: Bool) -> Outcome {
  case answered {
    True -> Allowed
    False -> Refused("")
  }
}

type Kind {
  /// A field of a context the host gates, read through the gated context.
  Field
  /// An SDK function `capability.functions` or
  /// `capability.session_functions` lists.
  Listed
  /// An SDK function checked via `reads_any_session_or_bound`: allowed on
  /// any bound handle (`Own`, `Other`) or `Host`, and needing its extra
  /// capability only when `Unbound`.
  BoundListed
  /// A `command.StateOp` run through the gated `Daemon.session_state`.
  Operation
  /// A shared library's read, run under its owner's handle.
  Feature
  /// A read that needs no capability for any session.
  Plain
}

/// A host call: `key` names it as the capability tables do, `needs` is what
/// it needs for the session its handle is bound to, and `other` what it
/// needs besides for any other session.
type Call {
  Call(
    key: String,
    kind: Kind,
    needs: List(Capability),
    other: Option(Capability),
    run: fn(Probe) -> Outcome,
  )
}

/// The extension a call runs for, the handle it passes, and the session it
/// reads.
type Probe {
  Probe(
    extension: extension.Extension,
    handle: storage.Storage,
    session: String,
  )
}

type Variant {
  /// Bound to `own`, reading `own`.
  Own
  /// Bound to `own`, reading `other`.
  Other
  /// Bound to no session, as a service's or a startup worker's handle is.
  Unbound
  /// The host's own handle, which may read any session.
  Host
}

fn field(
  context: String,
  name: String,
  needs: List(Capability),
  run: fn(extension.Extension) -> Outcome,
) -> Call {
  Call(context <> "." <> name, Field, needs, None, fn(probe: Probe) {
    run(probe.extension)
  })
}

fn listed(
  key: String,
  needs: List(Capability),
  other: Option(Capability),
  run: fn(storage.Storage, String) -> Outcome,
) -> Call {
  Call(key, Listed, needs, other, fn(probe: Probe) {
    run(probe.handle, probe.session)
  })
}

/// A read of a session's stored history.
fn reads(key: String, run: fn(storage.Storage, String) -> Outcome) -> Call {
  listed(key, [], Some(capability.History), run)
}

/// An SDK function checked through `storage.reads_any_session_or_bound`.
fn bound_reads(key: String, run: fn(storage.Storage) -> Outcome) -> Call {
  Call(key, BoundListed, [], Some(capability.History), fn(probe: Probe) {
    run(probe.handle)
  })
}

/// A read or change of a session's letters.
fn letters(
  key: String,
  needs: List(Capability),
  run: fn(storage.Storage, String) -> Outcome,
) -> Call {
  listed(key, needs, Some(capability.Correspondence), run)
}

/// A call that answers another session's ID, or changes its family row.
fn beyond(
  key: String,
  needs: List(Capability),
  run: fn(storage.Storage) -> Outcome,
) -> Call {
  listed(key, needs, None, fn(handle, _) { run(handle) })
}

fn fixture(uses: List(Capability)) -> extension.Extension {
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
type World {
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
fn world() -> World {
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
  list.each([own, other], fn(id) {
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
  })
  list.each([#(own, other), #(other, own)], fn(pair) {
    let #(id, peer) = pair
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
  })
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,?,'scout',1,0)",
      [sqlight.text(other), sqlight.text(own)],
    )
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
  // LCM's graph of each session: two leaves and a parent above them.
  let lcm =
    extension.session_storage_of(fixture([capability.History]), ledger, own)
  let assert Ok(_) = graph.initialise(lcm)
  let parents =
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
  let assert Ok(#(peer_registry, stop_peers)) =
    peers.start(["discord", "honcho"])
  let assert Ok(Nil) = store.stop_before_close(ledger, stop_peers)
  World(ledger, parents, recorded, process.new_subject(), peer_registry)
}

// --- The contexts the host hands extensions ---------------------------------

/// Whether the host's `invalidate` or `tell_refused` ran.
fn heard(world: World, what: String) -> Outcome {
  present(process.receive(world.heard, 0) == Ok(what))
}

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

fn host_context(world: World) -> host.Context {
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
fn daemon(world: World) -> extension.Daemon {
  extension.Daemon(
    "/tmp",
    inbox.extension_inbox(),
    fn(_, _, _) { Error("host upstream") },
    fixture_models,
    fn(_) { fn(_, _) { [coerce(1)] } },
    fn(_) { fn(_, model) { Some(extension.blank_model(model, "fixture")) } },
    fn(_) { True },
    fn() { [coerce(1)] },
    fn() { Ok([]) },
    fn() { Ok(retrieval.Finders([], [])) },
    fn(_, _, _) { process.send(world.heard, "invalidate") },
    fn(_, _) { process.send(world.heard, "tell_refused") },
    fn(_) { Some("host") },
    answering_state,
    answering_control,
    fn() { Ok(1) },
    answering_jobs(),
    hosts_answering(),
    worktree.origins(),
    fn(_) { Ok(worktree.capability([], [])) },
    fn(_) { dict.from_list([#(own, ["linked"])]) },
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

fn preparation(world: World) -> extension.Preparation {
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

fn startup(world: World) -> extension.Startup {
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

fn setup(world: World) -> extension.Setup {
  extension.Setup(inbox.extension_inbox(), storage.host(world.ledger))
}

fn bindings(world: World) -> transfer.BindingsContext {
  transfer.BindingsContext(
    [own],
    fn(_) { Some("url") },
    storage.host(world.ledger),
  )
}

fn activation(world: World) -> transfer.Activation {
  transfer.Activation(
    [own],
    inbox.extension_inbox(),
    storage.host(world.ledger),
  )
}

fn invocation(world: World) -> command.Invocation {
  command.Invocation(
    fn(_) { Ok(command.JsonState(json.null())) },
    own,
    storage.host(world.ledger),
    selection_answering(),
    fn(_, _, _) { process.send(world.heard, "invalidate") },
    fn() { Ok(10_001) },
  )
}

/// Each gated context: its fields in declaration order, its values, and
/// its values once the gate has seen `extension`. A new field changes the
/// count, so it fails `every_host_call_is_classified_test` until it is
/// named here, and a capability field until it has a row in `calls`.
fn contexts(
  world: World,
) -> List(
  #(
    String,
    List(String),
    List(dynamic.Dynamic),
    fn(extension.Extension) -> List(dynamic.Dynamic),
  ),
) {
  [
    #(
      "host.Context",
      [
        "inbox", "letters", "session", "workspace", "searches", "finders",
        "worktrees", "imagegens", "progress", "read_shell_output", "send_mail",
        "ask_moved", "correspondents", "session_state", "control", "stage_media",
        "kernel_resources", "origins", "peers", "invalidate", "storage",
        "intake_port",
      ],
      record_values(host_context(world)),
      fn(fixture) {
        record_values(extension.gate_host(host_context(world), fixture))
      },
    ),
    #(
      "extension.Daemon",
      [
        "home", "inbox", "upstream", "models", "efforts", "model_info", "chats",
        "sessions", "searches", "finders", "invalidate", "tell_refused",
        "moved_host", "session_state", "control", "intake_port", "kernel_jobs",
        "hosts", "origins", "worktrees", "linked_summaries", "storage",
      ],
      record_values(daemon(world)),
      fn(fixture) {
        record_values(extension.gate_daemon(daemon(world), fixture))
      },
    ),
    #(
      "extension.Preparation",
      [
        "owner", "skill_capabilities", "letters", "session", "workspace",
        "editor_overlay", "intake_port", "preferences", "project_files",
        "instructions", "hosts", "worktrees", "origins", "storage",
      ],
      record_values(preparation(world)),
      fn(fixture) {
        record_values(extension.gate_preparation(preparation(world), fixture))
      },
    ),
    #(
      "extension.Startup",
      [
        "inbox", "invalidate", "selection", "peers", "storage", "kernel_events",
        "editor_servers",
      ],
      record_values(startup(world)),
      fn(fixture) {
        record_values(extension.gate_startup(startup(world), fixture))
      },
    ),
    #(
      "extension.Setup",
      ["inbox", "storage"],
      record_values(setup(world)),
      fn(fixture) { record_values(extension.gate_setup(setup(world), fixture)) },
    ),
    #(
      "transfer.BindingsContext",
      ["sessions", "intake_url", "storage"],
      record_values(bindings(world)),
      fn(fixture) {
        record_values(extension.gate_bindings(bindings(world), fixture))
      },
    ),
    #(
      "transfer.Activation",
      ["sessions", "inbox", "storage"],
      record_values(activation(world)),
      fn(fixture) {
        record_values(extension.gate_activation(activation(world), fixture))
      },
    ),
    #(
      "command.Invocation",
      ["state", "session", "storage", "selection", "invalidate", "intake_port"],
      record_values(invocation(world)),
      fn(fixture) {
        record_values(extension.gate_invocation(invocation(world), fixture))
      },
    ),
  ]
}

// --- Probes of a gated field, by its type -----------------------------------

fn inbox_answers(world: World) -> fn(input.Inbox) -> Outcome {
  fn(inbox: input.Inbox) {
    outcome(inbox.waiting(storage.host(world.ledger), own, []))
  }
}

fn letters_answer(world: World) -> fn(sdk_mail.Letters) -> Outcome {
  fn(letters: sdk_mail.Letters) {
    outcome(letters.open_json(storage.host(world.ledger), own))
  }
}

fn worktrees_answer(world: World) -> fn(sdk_worktree.Worktrees) -> Outcome {
  fn(worktrees: sdk_worktree.Worktrees) {
    outcome(worktrees.list(storage.host(world.ledger), "/work", None, True))
  }
}

fn hosts_answer(reach: hosts.Hosts) -> Outcome {
  case reach.exists(coerce(Nil), 1) {
    Error(hosts.Unreachable(reason)) -> outcome(Error(reason))
    _ -> Allowed
  }
}

fn port_answers(port: fn() -> Result(Int, Nil)) -> Outcome {
  present(result.is_ok(port()))
}

fn state_answers(state: command.Context) -> Outcome {
  state.state(command.ModelGet)
  |> result.map_error(command.state_error_text)
  |> outcome
}

fn control_answers(control: session_control.Control) -> Outcome {
  outcome(control(session_control.Running(own)))
}

fn selection_answers(selection: sdk_selection.Selection) -> Outcome {
  outcome(selection.raise_cap("model", True))
}

fn register_discord_gateway(registry: peers.Peers) -> Outcome {
  case
    peers.register(
      registry,
      peers.discord_gateway(),
      peers.DiscordGateway(
        attachment: fn(_) { Ok(#(option.None, "")) },
        allowed: fn(_, _, _, _, _) { Ok(True) },
        reply: fn(_, _, _, _, _) { Ok(Nil) },
      ),
    )
  {
    Ok(Nil) -> Allowed
    Error("discord does not declare " <> capability) -> Refused(capability)
    Error(reason) -> Refused("unexpected: " <> reason)
  }
}

// --- The table --------------------------------------------------------------

/// Every host call, with what it needs, from robot-docs/extensions.md.
fn calls(world: World) -> List(Call) {
  list.flatten([
    field_calls(world),
    function_calls(world),
    list.map(operations(), operation_call(world, _)),
    feature_calls(world),
    plain_calls(),
  ])
}

fn field_calls(world: World) -> List(Call) {
  list.flatten([
    host_session_fields(world),
    host_service_fields(world),
    daemon_catalog_fields(world),
    daemon_service_fields(world),
    preparation_fields(world),
    startup_fields(world),
    transfer_and_command_fields(world),
  ])
}

fn host_session_fields(world: World) -> List(Call) {
  let inbox_answer = inbox_answers(world)
  let letters_answer = letters_answer(world)

  [
    on_host(world, "intake_port", [capability.Intake], fn(c) {
      port_answers(c.intake_port)
    }),
    on_host(world, "inbox", [capability.Inbox], fn(c) { inbox_answer(c.inbox) }),
    on_host(world, "invalidate", [capability.Invalidate], fn(c) {
      c.invalidate([], [], False)
      heard(world, "invalidate")
    }),
    on_host(world, "letters", [capability.Mail], fn(c) {
      letters_answer(c.letters)
    }),
    on_host(world, "send_mail", [capability.Mail], fn(c) {
      outcome(c.send_mail(own, "text", letter.Message))
    }),
    on_host(world, "control", [capability.SessionControl], fn(c) {
      control_answers(c.control)
    }),
    on_host(world, "session_state", [capability.SessionState], fn(c) {
      state_answers(c.session_state)
    }),
  ]
}

fn host_service_fields(world: World) -> List(Call) {
  let worktrees_answer = worktrees_answer(world)

  [
    on_host(world, "correspondents", [capability.Remote], fn(c) {
      outcome(c.correspondents(own, "scout"))
    }),
    on_host(world, "ask_moved", [capability.Remote], fn(c) {
      outcome(c.ask_moved(own, "scout", "question"))
    }),
    on_host(world, "stage_media", [capability.CellMedia], fn(c) {
      outcome(c.stage_media("cell", <<1>>))
    }),
    on_host(world, "read_shell_output", [capability.ShellOutput], fn(c) {
      outcome(c.read_shell_output("command", 0, 10))
    }),
    on_host(world, "searches", [capability.Providers], fn(c) {
      present(c.searches != [])
    }),
    on_host(world, "finders", [capability.Providers], fn(c) {
      outcome(c.finders())
    }),
    on_host(world, "imagegens", [capability.Providers], fn(c) {
      present(c.imagegens != [])
    }),
    on_host(
      world,
      "worktrees",
      [capability.Worktrees, capability.Sessions],
      fn(c) { worktrees_answer(c.worktrees) },
    ),
    on_host(
      world,
      "kernel_resources",
      [capability.KernelResources, capability.Sessions],
      fn(c) { outcome(c.kernel_resources.recorded(storage.host(world.ledger))) },
    ),
    field("host.Context", "peers", [capability.Providers], fn(fixture) {
      let discord = extension.Extension(..fixture, name: "discord")
      let context =
        host.Context(
          ..host_context(world),
          peers: peers.scope(world.peers, "discord"),
        )
      register_discord_gateway(extension.gate_host(context, discord).peers)
    }),
  ]
}

fn daemon_catalog_fields(world: World) -> List(Call) {
  let inbox_answer = inbox_answers(world)
  let worktrees_answer = worktrees_answer(world)

  [
    on_daemon(world, "inbox", [capability.Inbox], fn(d) {
      inbox_answer(d.inbox)
    }),
    on_daemon(world, "upstream", [capability.Upstream], fn(d) {
      outcome(d.upstream("profile", "model", own))
    }),
    on_daemon(world, "models", [capability.Models], fn(d) {
      present(d.models("profile", None) != [])
    }),
    on_daemon(world, "efforts", [capability.Models], fn(d) {
      present(d.efforts(option.None)("profile", "model") != [])
    }),
    on_daemon(world, "model_info", [capability.Models], fn(d) {
      present(d.model_info(option.None)("profile", "model") != None)
    }),
    on_daemon(world, "sessions", [capability.Sessions], fn(d) {
      present(d.sessions() != [])
    }),
    on_daemon(world, "linked_summaries", [capability.Sessions], fn(d) {
      present(d.linked_summaries([]) != dict.new())
    }),
    on_daemon(
      world,
      "worktrees",
      [capability.Worktrees, capability.Sessions],
      fn(d) {
        case d.worktrees(own) {
          Ok(service) -> worktrees_answer(service)
          Error(reason) -> outcome(Error(reason))
        }
      },
    ),
    on_daemon(world, "searches", [capability.Providers], fn(d) {
      outcome(d.searches())
    }),
    on_daemon(world, "finders", [capability.Providers], fn(d) {
      outcome(d.finders())
    }),
    on_daemon(world, "chats", [capability.Models], fn(d) {
      present(d.chats(fixture_profile()))
    }),
  ]
}

fn fixture_profile() -> profiles.Provider {
  let assert Ok(profile) =
    profiles.decode_saved(
      "fixture",
      dynamic.properties([
        #(dynamic.string("model"), dynamic.string("model")),
        #(dynamic.string("protocol"), dynamic.string("responses")),
      ]),
    )
  profile
}

fn daemon_service_fields(world: World) -> List(Call) {
  [
    on_daemon(world, "invalidate", [capability.Invalidate], fn(d) {
      d.invalidate([], [], False)
      heard(world, "invalidate")
    }),
    on_daemon(world, "tell_refused", [capability.Remote], fn(d) {
      d.tell_refused(own, "refused")
      heard(world, "tell_refused")
    }),
    on_daemon(world, "moved_host", [capability.Remote], fn(d) {
      some(d.moved_host(own))
    }),
    on_daemon(world, "session_state", [capability.SessionState], fn(d) {
      state_answers(d.session_state(own))
    }),
    on_daemon(world, "control", [capability.SessionControl], fn(d) {
      control_answers(d.control)
    }),
    on_daemon(world, "intake_port", [capability.Intake], fn(d) {
      port_answers(d.intake_port)
    }),
    on_daemon(world, "kernel_jobs", [capability.KernelJobs], fn(d) {
      case d.kernel_jobs.list(own, None) {
        Error(sdk_kernel.Unavailable(reason)) -> outcome(Error(reason))
        _ -> Allowed
      }
    }),
    on_daemon(world, "hosts", [capability.Hosts], fn(d) {
      hosts_answer(d.hosts)
    }),
  ]
}

fn preparation_fields(world: World) -> List(Call) {
  let letters_answer = letters_answer(world)
  let worktrees_answer = worktrees_answer(world)

  [
    on_preparation(world, "letters", [capability.Mail], fn(p) {
      letters_answer(p.letters)
    }),
    on_preparation(world, "editor_overlay", [capability.EditorOverlay], fn(p) {
      outcome(p.editor_overlay())
    }),
    on_preparation(world, "intake_port", [capability.Intake], fn(p) {
      port_answers(p.intake_port)
    }),
    on_preparation(world, "hosts", [capability.Hosts], fn(p) {
      hosts_answer(p.hosts)
    }),
    on_preparation(
      world,
      "worktrees",
      [capability.Worktrees, capability.Sessions],
      fn(p) { worktrees_answer(p.worktrees) },
    ),
  ]
}

fn startup_fields(world: World) -> List(Call) {
  let inbox_answer = inbox_answers(world)

  [
    on_startup(world, "inbox", [capability.Inbox], fn(s) {
      inbox_answer(s.inbox)
    }),
    on_startup(world, "invalidate", [capability.Invalidate], fn(s) {
      s.invalidate([], [], False)
      heard(world, "invalidate")
    }),
    on_startup(world, "selection", [capability.Selection], fn(s) {
      selection_answers(s.selection)
    }),
    field("extension.Startup", "peers", [capability.Providers], fn(fixture) {
      let discord = extension.Extension(..fixture, name: "discord")
      let context =
        extension.Startup(
          ..startup(world),
          peers: peers.scope(world.peers, "discord"),
        )
      register_discord_gateway(extension.gate_startup(context, discord).peers)
    }),
    on_startup(
      world,
      "kernel_events",
      [capability.KernelEvents, capability.Sessions],
      fn(s) { outcome(s.kernel_events.post(own, "probe", json.object([]))) },
    ),
    on_startup(
      world,
      "editor_servers",
      [capability.EditorOverlay, capability.Sessions],
      fn(s) { some(s.editor_servers(own)) },
    ),
  ]
}

fn transfer_and_command_fields(world: World) -> List(Call) {
  let inbox_answer = inbox_answers(world)

  [
    field("extension.Setup", "inbox", [capability.Inbox], fn(fixture) {
      inbox_answer(extension.gate_setup(setup(world), fixture).inbox)
    }),
    field(
      "transfer.BindingsContext",
      "intake_url",
      [capability.Intake],
      fn(fixture) {
        extension.gate_bindings(bindings(world), fixture).intake_url(own)
        |> option.is_some
        |> present
      },
    ),
    field("transfer.Activation", "inbox", [capability.Inbox], fn(fixture) {
      inbox_answer(extension.gate_activation(activation(world), fixture).inbox)
    }),
    field("command.Invocation", "intake_port", [capability.Intake], fn(fixture) {
      port_answers(
        extension.gate_invocation(invocation(world), fixture).intake_port,
      )
    }),
    field(
      "command.Invocation",
      "selection",
      [capability.Selection],
      fn(fixture) {
        selection_answers(
          extension.gate_invocation(invocation(world), fixture).selection,
        )
      },
    ),
    field(
      "command.Invocation",
      "invalidate",
      [capability.Invalidate],
      fn(fixture) {
        extension.gate_invocation(invocation(world), fixture).invalidate(
          [],
          [],
          False,
        )
        heard(world, "invalidate")
      },
    ),
  ]
}

fn on_host(
  world: World,
  name: String,
  needs: List(Capability),
  run: fn(host.Context) -> Outcome,
) -> Call {
  field("host.Context", name, needs, fn(fixture) {
    run(extension.gate_host(host_context(world), fixture))
  })
}

fn on_daemon(
  world: World,
  name: String,
  needs: List(Capability),
  run: fn(extension.Daemon) -> Outcome,
) -> Call {
  field("extension.Daemon", name, needs, fn(fixture) {
    run(extension.gate_daemon(daemon(world), fixture))
  })
}

fn on_preparation(
  world: World,
  name: String,
  needs: List(Capability),
  run: fn(extension.Preparation) -> Outcome,
) -> Call {
  field("extension.Preparation", name, needs, fn(fixture) {
    run(extension.gate_preparation(preparation(world), fixture))
  })
}

fn on_startup(
  world: World,
  name: String,
  needs: List(Capability),
  run: fn(extension.Startup) -> Outcome,
) -> Call {
  field("extension.Startup", name, needs, fn(fixture) {
    run(extension.gate_startup(startup(world), fixture))
  })
}

fn function_calls(world: World) -> List(Call) {
  list.flatten([
    selection_grant_calls(),
    selection_delivery_calls(),
    family_discovery_calls(),
    workspace_discovery_calls(world),
    session_discovery_calls(),
    family_control_calls(),
    session_workspace_calls(),
    history_snapshot_calls(),
    history_source_calls(),
    search_and_request_calls(),
    history_input_calls(),
    journal_calls(),
    mail_storage_calls(world),
    mail_relationship_calls(),
  ])
}

fn selection_grant_calls() -> List(Call) {
  [
    listed(
      "albedo_sdk/selection.grant_in",
      [capability.Selection],
      Some(capability.Sessions),
      fn(h, s) { in_connection(h, sdk_selection.grant_in(h, _, s)) },
    ),
    listed(
      "albedo_sdk/selection.acquire_grant_in",
      [capability.Selection],
      Some(capability.Sessions),
      fn(h, s) { in_connection(h, sdk_selection.acquire_grant_in(h, _, s)) },
    ),
    listed(
      "albedo_sdk/selection.with_effective_default",
      [capability.Selection],
      None,
      fn(h, _) {
        outcome(sdk_selection.with_effective_default(h, fn(_, _) { Ok(Nil) }))
      },
    ),
    listed(
      "albedo_sdk/selection.effective_grant_in",
      [capability.Selection],
      Some(capability.Sessions),
      fn(h, s) {
        in_connection(h, sdk_selection.effective_grant_in(h, _, s, True))
      },
    ),
    listed(
      "albedo_sdk/selection.acquire_effective_grant_in",
      [capability.Selection],
      Some(capability.Sessions),
      fn(h, s) {
        in_connection(h, sdk_selection.acquire_effective_grant_in(h, _, s, True))
      },
    ),
    listed(
      "albedo_sdk/selection.session_allows_in",
      [capability.Selection],
      Some(capability.Sessions),
      fn(h, s) { in_connection(h, sdk_selection.session_allows_in(h, _, s)) },
    ),
  ]
}

fn selection_delivery_calls() -> List(Call) {
  [
    listed(
      "albedo_sdk/selection.default_in",
      [capability.Selection],
      None,
      fn(h, _) {
        storage.query(h, fn(conn) {
          present(sdk_selection.default_in(h, conn, "run"))
        })
      },
    ),
    listed(
      "albedo_sdk/selection.session_enabled",
      [capability.Selection],
      None,
      fn(h, s) { present(sdk_selection.session_enabled(h, s, "run")) },
    ),
    listed(
      "albedo_sdk/selection.session_enabled_in",
      [capability.Selection],
      None,
      fn(h, s) {
        storage.query(h, fn(conn) {
          present(sdk_selection.session_enabled_in(h, conn, s, "run"))
        })
      },
    ),
    listed(
      "albedo_sdk/selection.deliverable",
      [capability.Selection],
      None,
      fn(h, s) { present(sdk_selection.deliverable(h, s, "run")) },
    ),
    listed(
      "albedo_sdk/selection.deliverable_in",
      [capability.Selection],
      None,
      fn(h, s) {
        storage.query(h, fn(conn) {
          present(sdk_selection.deliverable_in(h, conn, s, "run"))
        })
      },
    ),
  ]
}

fn family_discovery_calls() -> List(Call) {
  let sessions_ = [capability.Sessions]
  let nobody = fn(_, _) { Ok(None) }

  [
    // Discovery: answers another session's ID, or whether one works there.
    beyond("albedo_sdk/history.sessions", sessions_, fn(h) {
      outcome(history.sessions(h, "", False, False))
    }),
    beyond(
      "albedo_sdk/search.candidates",
      [capability.Sessions, capability.History],
      fn(h) { outcome(search.candidates(h, "needle")) },
    ),
    beyond("albedo_sdk/family.children", sessions_, fn(h) {
      outcome(family.children(h, own))
    }),
    beyond("albedo_sdk/family.get", sessions_, fn(h) {
      outcome(family.get(h, other))
    }),
    beyond("albedo_sdk/family.started_by", sessions_, fn(h) {
      outcome(family.started_by(h, other))
    }),
    beyond("albedo_sdk/family.resolve", sessions_, fn(h) {
      outcome(family.resolve(h, own, "scout"))
    }),
    beyond("albedo_sdk/family.locate", sessions_, fn(h) {
      outcome(family.locate(h, own, "scout", nobody))
    }),
    beyond("albedo_sdk/family.remote", sessions_, fn(h) {
      outcome(family.remote(h, own, "scout", nobody))
    }),
  ]
}

fn workspace_discovery_calls(world: World) -> List(Call) {
  let sessions_ = [capability.Sessions]
  let wt = world.worktree

  [
    beyond("albedo/workspace/worktree.get", sessions_, fn(h) {
      outcome(worktree.get(h, [], "/work", "repo/wt"))
    }),
    beyond("albedo/workspace/worktree.for_session", sessions_, fn(h) {
      some(worktree.for_session(h, other, "/elsewhere"))
    }),
    beyond("albedo/workspace/worktree.for_sessions", sessions_, fn(h) {
      present(worktree.for_sessions(h, [#(other, "/elsewhere")]) != dict.new())
    }),
    beyond("albedo/workspace/worktree.for_workspace", sessions_, fn(h) {
      some(worktree.for_workspace(h, "/work/wt"))
    }),
    beyond("albedo/workspace/worktree.list", sessions_, fn(h) {
      outcome(worktree.list(h, [], "/work", None, True))
    }),
    beyond("albedo/workspace/worktree.remove", sessions_, fn(h) {
      // The recorded checkout lies outside the host's worktree directory,
      // so a permitted call refuses to remove it.
      outcome(worktree.remove(h, [], [], "/work", "repo/wt", False))
    }),
    beyond("albedo/workspace/worktree.running_occupant", sessions_, fn(h) {
      some(worktree.running_occupant(h, wt))
    }),
    beyond("albedo/kernel/resources.recorded_kernels", sessions_, fn(h) {
      outcome(resources.capability().recorded(h))
    }),
  ]
}

fn session_discovery_calls() -> List(Call) {
  let sessions_ = [capability.Sessions]

  [
    beyond("albedo_sdk/sessions.find", sessions_, fn(h) {
      outcome(sessions.find(h, other))
    }),
    beyond("albedo_sdk/sessions.all", sessions_, fn(h) {
      outcome(sessions.all(h))
    }),
    beyond("albedo_sdk/sessions.occupied", sessions_, fn(h) {
      outcome(sessions.occupied(h, "/work"))
    }),
    beyond("albedo_sdk/sessions.counts_by_cwd", sessions_, fn(h) {
      outcome(sessions.counts_by_cwd(h, ["/work"]))
    }),
    beyond("albedo_sdk/sessions.in_origins", sessions_, fn(h) {
      outcome(sessions.in_origins(h, ["/work"]))
    }),
  ]
}

fn family_control_calls() -> List(Call) {
  [
    beyond("albedo_sdk/family.set_role", [capability.SessionControl], fn(h) {
      outcome(family.set_role(h, other, "lead"))
    }),
    beyond("albedo_sdk/family.set_verifier", [capability.SessionControl], fn(h) {
      outcome(family.set_verifier(h, other, "true"))
    }),
    listed(
      "albedo_sdk/session_prompts.read_metadata_for",
      [],
      Some(capability.Sessions),
      fn(h, s) { outcome(session_prompts.read_metadata_for(h, s)) },
    ),
    listed(
      "albedo_sdk/session_prompts.read_for",
      [],
      Some(capability.Sessions),
      fn(h, s) { outcome(session_prompts.read_for(h, s)) },
    ),
    listed(
      "albedo_sdk/session_prompts.read_assistant_name_for",
      [],
      Some(capability.Sessions),
      fn(h, s) { outcome(session_prompts.read_assistant_name_for(h, s)) },
    ),
  ]
}

fn session_workspace_calls() -> List(Call) {
  [
    // A session's workspace, which every `Sessions` listing shows.
    listed(
      "albedo_sdk/sessions.describe",
      [],
      Some(capability.Sessions),
      fn(h, s) { outcome(sessions.describe(h, [s])) },
    ),
    listed(
      "albedo_sdk/sessions.agent_snapshots",
      [],
      Some(capability.Sessions),
      fn(h, s) { outcome(sessions.agent_snapshots(h, [s])) },
    ),
  ]
}

fn history_snapshot_calls() -> List(Call) {
  let forged = fn(session) { transcript.Snapshot(session, 1_000_000, 0) }

  [
    // A session's stored history.
    reads("albedo_sdk/history.get", fn(h, s) { outcome(history.get(h, s)) }),
    reads("albedo_sdk/history.find", fn(h, s) { outcome(history.find(h, s)) }),
    reads("albedo_sdk/history.acp_marker", fn(h, s) {
      outcome(history.acp_marker(h, s))
    }),
    reads("albedo_sdk/history.snapshot", fn(h, s) {
      outcome(history.snapshot(h, s))
    }),
    reads("albedo_sdk/history.in_snapshot", fn(h, s) {
      outcome(history.in_snapshot(h, s, fn(_, _, _) { Ok(Nil) }))
    }),
    reads("albedo_sdk/history.source_stats", fn(h, s) {
      outcome(history.source_stats(h, forged(s), 1_000_000))
    }),
    reads("albedo_sdk/history.latest_user_seq", fn(h, s) {
      outcome(history.latest_user_seq(h, forged(s), 1))
    }),
  ]
}

fn history_source_calls() -> List(Call) {
  let forged = fn(session) { transcript.Snapshot(session, 1_000_000, 0) }

  [
    reads("albedo_sdk/history.rows_before", fn(h, s) {
      outcome(history.rows_before(h, forged(s), 1_000_000))
    }),
    reads("albedo_sdk/history.conversation_page", fn(h, s) {
      outcome(history.conversation_page(h, forged(s), 0, 10))
    }),
    reads("albedo_sdk/history.fold_sources", fn(h, s) {
      outcome(
        history.fold_sources(h, forged(s), 0, 1_000_000, Nil, fn(_, _) {
          transcript.Continue(Nil)
        }),
      )
    }),
    reads("albedo_sdk/history.uploaded_image", fn(h, s) {
      outcome(history.uploaded_image(h, s, None, 0, 0))
    }),
    reads("albedo_sdk/history.seqs", fn(h, s) {
      outcome(history.seqs(h, s, 0, 10))
    }),
    reads("albedo_sdk/history.seqs_in", fn(h, s) {
      outcome(storage.reading(h, history.seqs_in(h, _, s, 0, 10)))
    }),
    reads("albedo_sdk/history.spans", fn(h, s) {
      outcome(history.spans(h, s, [#(0, 1_000_000)]))
    }),
    reads("albedo_sdk/history.context_use", fn(h, s) {
      outcome(history.context_use(h, s))
    }),
  ]
}

fn search_and_request_calls() -> List(Call) {
  let forged = fn(session) { transcript.Snapshot(session, 1_000_000, 0) }

  [
    reads("albedo_sdk/search.newest", fn(h, s) {
      outcome(search.newest(h, s, "needle", 3))
    }),
    reads("albedo_sdk/search.page", fn(h, s) {
      outcome(search.page(h, s, "needle", 0, 1_000_000, 0, 10))
    }),
    reads("albedo_sdk/search.page_without", fn(h, s) {
      outcome(search.page_without(h, s, "needle", 0, 1_000_000, 0, 10, None))
    }),
    reads("albedo_sdk/search.passages", fn(h, s) {
      outcome(search.passages(h, s, ["needle"], [], 1000))
    }),
    reads("albedo_sdk/search.walk", fn(h, s) {
      outcome(search.walk(h, s, 0, search.Newer, 10))
    }),
    reads("albedo_sdk/search.last_row", fn(h, s) {
      outcome(search.last_row(h, s))
    }),
    reads("albedo_sdk/search.running_call", fn(h, s) {
      outcome(search.running_call(h, s))
    }),
    reads("albedo_sdk/search.transcript_grep", fn(h, s) {
      outcome(search.transcript_grep(h, s, "needle", 5, 0, None, None, False))
    }),
    reads("albedo_sdk/tool.transcript_read", fn(h, s) {
      outcome(tool.transcript_read(h, s, 0, None, 0, 4000))
    }),
    reads("albedo_sdk/tool.source_page", fn(h, s) {
      outcome(tool.source_page(h, forged(s), 0, 1_000_000, "row", 0, 4000))
    }),
    reads("albedo_sdk/request_history.last_turn", fn(h, s) {
      outcome(requests.last_turn(h, s))
    }),
    reads("albedo_sdk/request_history.outputs", fn(h, s) {
      outcome(requests.outputs(h, s, [2]))
    }),
    reads("albedo_sdk/trace_source.capture", fn(h, s) {
      outcome(trace_source.capture(h, s, trace_source.WholeSession))
    }),
    reads("albedo_sdk/trace_source.collect", fn(h, s) {
      let bounds = trace_source.Bounds(s, trace_source.WholeSession, 1, 1, 0)
      outcome(
        trace_source.collect(
          h,
          bounds,
          1000,
          Nil,
          fn(_, _) { Ok(Nil) },
          fn(_, _) { Ok(Nil) },
        ),
      )
    }),
  ]
}

fn history_input_calls() -> List(Call) {
  [
    beyond("albedo_sdk/images.reader", [capability.History], fn(h) {
      let hash = digest.hex(digest.sha256(<<"aGVsbG8=":utf8>>))
      present(result.is_ok(sdk_images.reader(h)(hash)))
    }),
    beyond("albedo_sdk/history.read_input", [capability.History], fn(h) {
      present(
        result.is_ok(history.read_input(
          h,
          transcript_codec.pack(types.User("hi")),
        )),
      )
    }),
    bound_reads("albedo_sdk/images.bytes", fn(h) {
      let assert Ok(image) = types.image("image/png", "aGVsbG8=", 1, 1, 5)
      present(result.is_ok(sdk_images.bytes(h, image)))
    }),
  ]
}

fn journal_calls() -> List(Call) {
  [
    reads("albedo/kernel/journal.get", fn(h, s) {
      outcome(journal.get(h, s <> "/cell"))
    }),
    reads("albedo/kernel/journal.find_call", fn(h, s) {
      outcome(journal.find_call(h, s <> "/cell"))
    }),
    reads("albedo/kernel/journal.draft", fn(h, s) {
      outcome(journal.draft(h, s <> "/cell", []))
    }),
    reads("albedo/kernel/journal.prepare", fn(h, s) {
      outcome(journal.prepare(h, s <> "/cell", [], False))
    }),
    reads("albedo/kernel/journal.unfinished", fn(h, s) {
      outcome(journal.unfinished(h, s))
    }),
    reads("albedo/kernel/journal.recent", fn(h, s) {
      outcome(journal.recent(h, s, 5))
    }),
    reads("albedo/kernel/journal.trace", fn(h, s) {
      some(journal.trace(h, s <> "/cell"))
    }),
    reads("albedo/kernel/journal.saved_trace", fn(h, s) {
      some(journal.saved_trace(h, s <> "/cell"))
    }),
  ]
}

fn mail_storage_calls(world: World) -> List(Call) {
  [
    // A session's letters: the inbox reads need `Inbox`, which posts them.
    letters("albedo_sdk/mail.statuses_in", [capability.Inbox], fn(h, s) {
      in_connection(h, sdk_mail.statuses_in(h, _, [s <> "-asked"]))
    }),
    letters("albedo_sdk/mail.queued_in", [capability.Inbox], fn(h, s) {
      in_connection(h, sdk_mail.queued_in(h, _, [s]))
    }),
    letters("albedo_sdk/mail.undelivered_in", [capability.Inbox], fn(h, s) {
      in_connection(h, sdk_mail.undelivered_in(h, _, "group-" <> s, "", 10))
    }),
    letters("albedo_sdk/mail.delivered_in", [capability.Inbox], fn(h, s) {
      in_connection(h, sdk_mail.delivered_in(h, _, "group-" <> s, "", 10))
    }),
    letters("albedo_sdk/mail.file_in", [capability.Inbox], fn(h, s) {
      let filed =
        in_connection(h, sdk_mail.file_in(h, _, "group-" <> s, [s <> "-loose"]))
      // A filed letter keeps its grouping, so unfile it for the next probe.
      let assert Ok(_) =
        store_fixture.write(
          world.ledger,
          "UPDATE mail SET key=NULL WHERE id=?",
          [
            sqlight.text(s <> "-loose"),
          ],
        )
      filed
    }),
    letters(
      "albedo_sdk/mail.requested",
      [capability.Mail, capability.Sessions],
      fn(h, s) { outcome(sdk_mail.requested(h, s)) },
    ),
    letters("albedo_sdk/mail.open_counts", [capability.Mail], fn(h, s) {
      outcome(sdk_mail.open_counts(h, [s]))
    }),
  ]
}

fn mail_relationship_calls() -> List(Call) {
  [
    // The inbox and letters the host hands extensions, by field.
    letters("albedo_sdk/input.withdraw", [], fn(h, s) {
      outcome(inbox.extension_inbox().withdraw(h, s, s <> "-spare"))
    }),
    letters("albedo_sdk/input.waiting", [], fn(h, s) {
      outcome(inbox.extension_inbox().waiting(h, s, [s <> "-loose"]))
    }),
    letters("albedo_sdk/mail.owed_requesters", [], fn(h, s) {
      outcome(mail.letters().owed_requesters(h, s))
    }),
    // It reads both sessions it names: as the child and as the parent.
    letters("albedo_sdk/mail.owes_reply", [], fn(h, s) {
      outcome(mail.letters().owes_reply(h, s, own))
    }),
    letters("albedo_sdk/mail.owes_reply", [], fn(h, s) {
      outcome(mail.letters().owes_reply(h, own, s))
    }),
    letters("albedo_sdk/mail.crossed", [], fn(h, s) {
      outcome(mail.letters().crossed(h, s, own))
    }),
    letters("albedo_sdk/mail.crossed", [], fn(h, s) {
      outcome(mail.letters().crossed(h, own, s))
    }),
    letters("albedo_sdk/mail.open_json", [], fn(h, s) {
      outcome(mail.letters().open_json(h, s))
    }),
  ]
}

/// Running `op` through a service's `Daemon.session_state`.
fn operation_call(world: World, op: command.StateOp) -> Call {
  Call(
    "albedo_sdk/command." <> command.operation_name(op),
    Operation,
    [capability.SessionState],
    other_session_needs(op),
    fn(probe: Probe) {
      let daemon =
        extension.gate_daemon(
          extension.Daemon(..daemon(world), storage: probe.handle),
          probe.extension,
        )
      daemon.session_state(probe.session).state(op)
      |> result.map_error(command.state_error_text)
      |> outcome
    },
  )
}

/// LCM's reads, which a dependent calls with its own handle.
fn feature_calls(world: World) -> List(Call) {
  let parent = fn(session) {
    let assert Ok(parent) = dict.get(world.parents, session)
    parent
  }
  let feature = fn(name, run: fn(storage.Storage, String) -> Outcome) {
    Call(
      "albedo_lcm/graph." <> name,
      Feature,
      [],
      Some(capability.History),
      fn(probe: Probe) { run(probe.handle, probe.session) },
    )
  }
  [
    feature("frontier", fn(h, s) { outcome(graph.frontier(h, s)) }),
    feature("last_seq", fn(h, s) { outcome(graph.last_seq(h, s)) }),
    feature("child_nodes", fn(h, s) { outcome(graph.child_nodes(h, parent(s))) }),
    feature("spans", fn(h, s) {
      outcome(
        graph.spans(h, s, [
          graph.Node(parent(s), 1, 0, 1_000_000, "", False, None),
        ]),
      )
    }),
  ]
}

/// What a caller asks about the sessions it names.
fn plain_calls() -> List(Call) {
  let plain = fn(key, run: fn(storage.Storage, String) -> Outcome) {
    Call(key, Plain, [], None, fn(probe: Probe) {
      run(probe.handle, probe.session)
    })
  }
  [
    plain("albedo_sdk/family.closed", fn(h, s) { outcome(family.closed(h, s)) }),
    plain("albedo_sdk/sessions.names", fn(h, s) {
      outcome(sessions.names(h, [s]))
    }),
    plain("albedo_sdk/sessions.standing", fn(h, s) {
      outcome(sessions.standing(h, s))
    }),
    plain("albedo_sdk/sessions.importing", fn(h, s) {
      outcome(sessions.importing(h, [own, s]))
    }),
  ]
}

/// One of each `command.StateOp`, checked against the constructors
/// `sdk/command` declares.
fn operations() -> List(command.StateOp) {
  [
    command.ModelGet,
    command.ModelSelect("m", None, None),
    command.EffortGet,
    command.EffortSelect("high", command.UserCall),
    command.TierGet,
    command.TierSelect(None, command.UserCall),
    command.CompactAtGet,
    command.CompactAtSet(None),
    command.NameGet,
    command.NameSelect(None),
    command.NameSuggest("n"),
    command.ContextSummary,
    command.Compact(None),
    command.ContextPage("history", 0),
    command.Submit("d", "t", "c"),
    command.Refresh,
    command.ReloadCatalogs,
    command.QueueRead(1),
    command.QueueDrop([]),
    command.QueueArrange([]),
    command.QuietTurn(False),
    command.KernelReport,
    command.KernelUpgrade,
    command.KernelRestart,
    command.KernelRestartOf("s", command.UserCall),
    command.KernelJobs,
    command.KernelStopJob("j"),
    command.Accounts,
    command.KernelRead,
    command.KernelEnsure,
    command.ExtensionChanged("/extensions/example"),
    command.Shake([]),
  ]
}

/// What running `op` on a session other than the handle's needs besides
/// `SessionState`: its queue of letters needs `Correspondence`; its context,
/// kernel output, jobs, and the media its history holds need `History`;
/// its settings, its turn, and starting or stopping its kernel and jobs
/// need nothing more. No catch-all, so a new operation fails to compile
/// here until it is classified.
fn other_session_needs(op: command.StateOp) -> Option(Capability) {
  case op {
    command.QueueRead(..) | command.QueueDrop(..) | command.QueueArrange(..) ->
      Some(capability.Correspondence)
    command.ContextSummary
    | command.ContextPage(..)
    | command.Shake(..)
    | command.KernelJobs(..)
    | command.KernelRead(..)
    | command.KernelEnsure -> Some(capability.History)
    command.ModelGet
    | command.ModelSelect(..)
    | command.EffortGet
    | command.EffortSelect(..)
    | command.TierGet
    | command.TierSelect(..)
    | command.CompactAtGet
    | command.CompactAtSet(..)
    | command.NameGet
    | command.NameSelect(..)
    | command.NameSuggest(..)
    | command.Compact(..)
    | command.Submit(..)
    | command.Refresh
    | command.ReloadCatalogs
    | command.QuietTurn(..)
    | command.KernelReport
    | command.KernelUpgrade
    | command.KernelRestart
    | command.KernelRestartOf(..)
    | command.KernelStopJob(..)
    | command.Accounts
    | command.ExtensionChanged(..) -> None
  }
}

// --- The checks -------------------------------------------------------------

fn variants(kind: Kind) -> List(Variant) {
  case kind {
    Field -> [Unbound]
    BoundListed -> [Own, Unbound, Host]
    Feature -> [Own, Other, Unbound]
    Listed | Operation | Plain -> [Own, Other, Unbound, Host]
  }
}

/// What `call` needs through `variant`'s handle.
fn required(call: Call, variant: Variant) -> List(Capability) {
  let extra = case call.other {
    Some(wanted) -> [wanted]
    None -> []
  }
  case variant, call.kind {
    // A host handle reads any session, but the gate still applies the
    // extension's `uses` to the context it serves.
    Host, Operation -> call.needs
    Host, _ -> []
    Own, _ -> call.needs
    Other, _ | Unbound, _ -> list.append(call.needs, extra) |> list.unique
  }
}

fn run(
  world: World,
  call: Call,
  variant: Variant,
  uses: List(Capability),
) -> Outcome {
  let fixture = fixture(uses)
  let #(handle, session) = case variant {
    Own -> #(extension.session_storage_of(fixture, world.ledger, own), own)
    Other -> #(extension.session_storage_of(fixture, world.ledger, own), other)
    Unbound -> #(extension.storage_of(fixture, world.ledger), own)
    Host -> #(storage.host(world.ledger), other)
  }
  call.run(Probe(fixture, handle, session))
}

/// Whether `outcome` refuses for want of one of `wanted`.
fn refuses_for(outcome: Outcome, wanted: List(Capability)) -> Bool {
  case outcome {
    Allowed -> False
    Refused("") -> True
    Refused(name) ->
      list.any(wanted, fn(each) { capability.name(each) == name })
  }
}

/// For every call, through each handle it can be given: leaving out any one
/// capability refuses the call, naming that capability, exactly when the
/// call needs it; declaring exactly what it needs runs it; declaring
/// nothing refuses it unless it needs nothing.
/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn each_host_call_needs_exactly_its_capabilities_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let world = world()
  // `running_occupant` finds the running session that works in the
  // worktree.
  bus_queues.mark_running(own, True)
  let mismatches =
    list.flat_map(calls(world), fn(call) {
      list.flat_map(variants(call.kind), fn(variant) {
        let needs = required(call, variant)
        let label = fn(uses) {
          call.key <> " " <> string.inspect(variant) <> " " <> uses
        }
        let without =
          list.filter_map(every, fn(left_out) {
            let got =
              run(
                world,
                call,
                variant,
                list.filter(every, fn(each) { each != left_out }),
              )
            let expected = case list.contains(needs, left_out), got {
              False, _ -> Allowed
              // A stand-in that answers no error names nothing.
              True, Refused("") -> got
              True, _ -> Refused(capability.name(left_out))
            }
            case got == expected {
              True -> Error(Nil)
              False ->
                Ok(#(
                  label("without " <> capability.name(left_out)),
                  expected,
                  got,
                ))
            }
          })
        let exact = case run(world, call, variant, needs) {
          Allowed -> []
          got -> [#(label("with exactly its needs"), Allowed, got)]
        }
        let none = run(world, call, variant, [])
        let bare = case needs == [] && none != Allowed {
          True -> [#(label("with nothing"), Allowed, none)]
          False ->
            case needs != [] && !refuses_for(none, needs) {
              True -> [#(label("with nothing"), Refused("its needs"), none)]
              False -> []
            }
        }
        list.flatten([without, exact, bare])
      })
    })
  bus_queues.mark_running(own, False)
  assert mismatches == []
  assert store.close(world.ledger) == Ok(Nil)
}

/// The table names every host call: every capability, every gated context
/// field, every function the capability tables list and every operation
/// `sdk/command` declares. The gate leaves every other field of a context
/// as the host built it.
pub fn every_host_call_is_classified_test() -> Nil {
  let world = world()
  let calls = calls(world)
  assert list.map(every, position)
    == list.index_map(every, fn(_, index) { index })
  let keys = classified_keys(calls, _)
  let fields = keys(Field)
  assert fields == classified_names(capability.fields, fn(_) { True })
  assert list.append(keys(Listed), keys(BoundListed))
    |> list.unique
    |> list.sort(string.compare)
    == classified_names(
      list.append(capability.functions, capability.session_functions),
      fn(module) { module != "albedo_sdk/command" },
    )
  let ops = keys(Operation)
  let declared =
    list.map(declared_operations(), fn(name) { "albedo_sdk/command." <> name })
    |> list.sort(string.compare)
  assert ops == declared
  assert list.length(ops) == list.length(operations())
  // Every `command` entry in the tables names a declared operation.
  assert list.all(
    classified_names(capability.session_functions, fn(module) {
      module == "albedo_sdk/command"
    }),
    list.contains(ops, _),
  )
  // A field the table does not gate keeps the host's value.
  let fixture = fixture([])
  list.each(contexts(world), fn(context) {
    let #(name, names, original, gated) = context
    let assert [_, ..values] = original
    let assert [_, ..after] = gated(fixture)
    assert #(name, list.length(values)) == #(name, list.length(names))
    let changed =
      list.zip(names, list.zip(values, after))
      |> list.filter_map(fn(entry) {
        case entry.1.0 == entry.1.1 {
          True -> Error(Nil)
          False -> Ok(name <> "." <> entry.0)
        }
      })
    // Declaring nothing denies every capability field and nothing else.
    let gated =
      list.filter(fields, fn(key) { string.starts_with(key, name <> ".") })
    assert list.sort(changed, string.compare) == gated
  })
  assert store.close(world.ledger) == Ok(Nil)
}

fn classified_keys(calls: List(Call), kind: Kind) -> List(String) {
  list.filter_map(calls, fn(call) {
    case call.kind == kind {
      True -> Ok(call.key)
      False -> Error(Nil)
    }
  })
  |> list.unique
  |> list.sort(string.compare)
}

fn classified_names(
  entries: List(#(String, String, Capability)),
  keep: fn(String) -> Bool,
) -> List(String) {
  list.filter_map(entries, fn(entry) {
    case keep(entry.0) {
      True -> Ok(entry.0 <> "." <> entry.1)
      False -> Error(Nil)
    }
  })
  |> list.unique
  |> list.sort(string.compare)
}

/// The constructors `command.StateOp` declares, read from its source: each
/// line of the type's body that starts with a capital letter.
fn declared_operations() -> List(String) {
  let assert Ok(source) =
    read_file("../../packages/albedo_sdk/src/albedo_sdk/command.gleam")
  let assert Ok(source) = bit_array.to_string(source)
  let assert Ok(#(_, body)) = string.split_once(source, "pub type StateOp {\n")
  let assert Ok(#(body, _)) = string.split_once(body, "\n}\n")
  string.split(body, "\n")
  |> list.filter_map(fn(line) {
    let line = string.trim_start(line)
    case string.first(line) {
      Ok(first) ->
        case
          string.uppercase(first) == first && string.lowercase(first) != first
        {
          True ->
            string.split(line, "(")
            |> list.first
            |> result.map(string.trim)
          False -> Error(Nil)
        }
      Error(Nil) -> Error(Nil)
    }
  })
}

// --- Regressions ------------------------------------------------------------

/// A refused change to letters changes nothing, and one letter to a session
/// the handle may not reach refuses a whole read (ed8386ab9, d55365010).
pub fn a_refused_letter_change_leaves_the_inbox_as_it_was_test() -> Nil {
  let world = world()
  let ledger = world.ledger
  let host = storage.host(ledger)
  let bound =
    extension.session_storage_of(fixture([capability.Inbox]), ledger, own)
  let undelivered = fn() {
    let assert Ok(page) =
      storage.query(host, sdk_mail.undelivered_in(
        host,
        _,
        "group-" <> other,
        "",
        10,
      ))
    list.length(page)
  }
  let before = undelivered()
  assert storage.query(
      bound,
      sdk_mail.file_in(bound, _, "group-" <> other, [
        other <> "-loose",
      ]),
    )
    == no_correspondence()
  assert undelivered() == before
  assert storage.query(
      bound,
      sdk_mail.statuses_in(bound, _, [
        own <> "-asked",
        other <> "-asked",
      ]),
    )
    == no_correspondence()
  assert inbox.extension_inbox().withdraw(bound, other, other <> "-loose")
    == no_correspondence()
  assert inbox.extension_inbox().waiting(host, other, [other <> "-loose"])
    == Ok([other <> "-loose"])
  assert store.close(ledger) == Ok(Nil)
}

/// Each place the host hands an extension a context gates it for that
/// extension: its startup, its preparation, its routes, which share one
/// host context, and its service. A route's handle is bound to the calling
/// session and a service's to none (bae233cda, 79e8f5719).
pub fn every_entry_point_gates_its_extension_test() -> Nil {
  let world = world()
  let ledger = world.ledger
  let seen = process.new_subject()
  let invalidated = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [reporting("open", every, seen), reporting("closed", [], seen)],
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(names, _, _) { process.send(invalidated, names) },
        selection.capability([], []),
        peers.empty(),
        extension.unscoped(ledger),
        sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
        editor_mcp.no_servers(),
      ),
    )
  assert process.receive(invalidated, 10_000) == Ok(["open"])
  assert process.receive(invalidated, 100) == Error(Nil)

  let composed =
    composition.compose(
      base.contribution(),
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      own,
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let refused = fn(name, capability) {
    Error(name <> " does not declare " <> capability)
  }
  let #(stage, overlay) = report(seen)
  assert stage == "open overlay"
  assert overlay != refused("open", "editor_overlay")
  assert report(seen)
    == #("closed overlay", refused("closed", "editor_overlay"))

  let routes = composition.routes(composed)
  let context = host_context(world)
  let assert Ok(open) = list.key_find(routes, "open")
  let assert Ok(_) = open(context, "open.go", dynamic.nil())
  assert report(seen) == #("open control", Ok(Nil))
  assert report(seen) == #("open own history", Ok(Nil))
  assert report(seen) == #("open other history", Ok(Nil))
  let assert Ok(closed) = list.key_find(routes, "closed")
  let assert Ok(_) = closed(context, "closed.go", dynamic.nil())
  assert report(seen)
    == #("closed control", refused("closed", "session_control"))
  assert report(seen) == #("closed own history", Ok(Nil))
  assert report(seen) == #("closed other history", refused("closed", "history"))

  let request =
    request.new() |> request.set_method(http.Post) |> request.set_body(<<>>)
  let live = request.new() |> request.set_body(coerce(Nil))
  let assert Ok(service) = extension.service(installed, "open")
  service.handle(daemon(world), [], request, live)
  assert report(seen) == #("open upstream", Error("host upstream"))
  assert report(seen) == #("open service history", Ok(Nil))
  let assert Ok(service) = extension.service(installed, "closed")
  service.handle(daemon(world), [], request, live)
  assert report(seen) == #("closed upstream", refused("closed", "upstream"))
  assert report(seen)
    == #("closed service history", refused("closed", "history"))

  composition.close(composed)
  assert store.close(ledger) == Ok(Nil)
}

/// An extension whose startup, route, preparation, and service each use a
/// capability and read history, and report what they answered, declaring
/// only `uses`.
fn reporting(
  name: String,
  uses: List(Capability),
  seen: process.Subject(#(String, Result(Nil, String))),
) -> extension.Extension {
  let report = fn(stage, answer: Result(a, String)) {
    process.send(seen, #(name <> " " <> stage, result.replace(answer, Nil)))
  }
  extension.Extension(
    name,
    name,
    [],
    [
      extension.StartupPlugin(fn(startup) {
        startup.invalidate([name], [], False)
        Ok([])
      }),
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, routes: [
          #(name, fn(context: host.Context, _, _) {
            report("control", context.control(session_control.Running(own)))
            report("own history", history.get(context.storage, context.session))
            report("other history", history.get(context.storage, other))
            Ok(json.null())
          }),
        ]),
      ),
      extension.OwnedManagedPlugin(fn(preparation) {
        report("overlay", preparation.editor_overlay())
        Ok(None)
      }),
      extension.ServicePlugin(
        extension.Service(
          fn(_, _) { extension.Admission(extension.DaemonToken, 0) },
          fn(daemon, _, _, _) {
            report("upstream", daemon.upstream("p", "m", own))
            report("service history", history.get(daemon.storage, own))
            response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
          },
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

fn report(
  seen: process.Subject(#(String, Result(Nil, String))),
) -> #(String, Result(Nil, String)) {
  let assert Ok(value) = process.receive(seen, 10_000)
  value
}

fn no_correspondence() -> Result(a, String) {
  Error("fixture does not declare correspondence")
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, dynamic.Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "tuple_to_list")
fn record_values(record: a) -> List(dynamic.Dynamic)
