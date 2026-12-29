//// Who may switch, close and cancel which session through the agents tool,
//// what a cancel stops, and how a child's verifier gates its answer
//// (`albedo_ext_agents`, robot-docs/agent-sessions.md and the `agents`
//// binding's docs in python/bindings/session/albedo_plugins/agents.py).
////
//// The contract: a session may switch, close or cancel its own children
//// and the peers it started, and no one else, not even a grandchild or
//// itself; a refused call reaches the coordinator with nothing. A cancel
//// stops the session's turn, and with `tree` the turns of everything
//// beneath it, parents first; it answers the sessions that were running,
//// so the handle reads True when a turn ran. `cancel_all` does that for
//// every child of the caller. A child with a verifier may not submit its
//// result to its parent until the command exits 0, and only the parent may
//// change that command.
////
//// Defects: a stranger, a grandparent, a sibling or the session itself
//// allowed to stop or close one; a refused call that still reaches the
//// coordinator; a cancel with `tree` that misses a descendant, stops one
//// before its parent, or answers sessions that were not running; a result
//// that reaches the parent while its verifier fails, a blocker report or
//// sibling mail that the gate stops, and a verifier a sibling or the child
//// can change. The tool runs in process over a real family store with a
//// coordinator that records what it is asked; families of up to seven
//// roots, children and peers are generated, and every caller and target
//// pair is tried. The verifier runs as the real helper process.

import albedo/assembly/composition/extensions
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_workspace
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_ext_agents/extension as agents_extension
import albedo_file
import albedo_model as types
import albedo_sdk/capabilities
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/host
import albedo_sdk/hosts
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/location
import albedo_sdk/peers
import albedo_sdk/session_control as control
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree as checkout
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import sqlight

import albedo_property
import gleam/int
import gleam/string
import qcheck.{type Generator}

/// A cancel on a peer stopped only the peer and answered no sessions, so
/// `cancel()` read False while its turn ran, and `tree=True` left what ran
/// beneath it running. It answers like a child's: what was running, the
/// peer and, with the tree, its children, parents first.
pub fn cancelling_a_peer_answers_and_stops_beneath_it_test() -> Nil {
  let home = scratch.directory("agents-control-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.create(ledger, info("starter", home))
  let assert Ok(_) = conversation.create(ledger, info("peer", home))
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE sessions SET started_by=? WHERE id=?", [
      sqlight.text("starter"),
      sqlight.text("peer"),
    ])
  let assert Ok(_) =
    conversation.create_child(
      ledger,
      info("helper", home),
      "peer",
      "helper",
      "",
      None,
      None,
    )
  let world =
    World(
      host,
      process.new_subject(),
      dict.from_list([#("peer", True), #("helper", True)]),
    )
  let assert Ok(alone) =
    call(world, "starter", "agents.cancel", [
      #("id", json.string("peer")),
      #("tree", json.bool(False)),
    ])
  assert json.to_string(alone) == "[\"peer\"]"
  assert drain(world) == [control.Stop("peer")]
  let assert Ok(tree) =
    call(world, "starter", "agents.cancel", [
      #("id", json.string("peer")),
      #("tree", json.bool(True)),
    ])
  assert json.to_string(tree) == "[\"peer\",\"helper\"]"
  assert drain(world) == [control.Stop("peer"), control.Stop("helper")]
  runtime.stop(host)
}

type World {
  World(
    host: runtime.Runtime,
    asked: Subject(control.Op),
    running: Dict(String, Bool),
  )
}

type Kind {
  Root
  /// A child of an earlier session.
  ChildOf(Int)
  /// A root peer an earlier session started.
  PeerOf(Int)
}

type Node {
  Node(kind: Kind, running: Bool)
}

fn node(index: Int) -> Generator(Node) {
  let kind = case index {
    0 -> qcheck.return(Root)
    _ ->
      // Often under the session just made, so chains three deep, where a
      // cancel with the tree must reach a grandchild, are common.
      qcheck.from_weighted_generators(#(1, qcheck.return(Root)), [
        #(3, qcheck.return(ChildOf(index - 1))),
        #(2, qcheck.map(qcheck.bounded_int(0, index - 1), ChildOf)),
        #(2, qcheck.map(qcheck.bounded_int(0, index - 1), PeerOf)),
      ])
  }
  qcheck.map2(kind, qcheck.bool(), Node)
}

fn generated() -> Generator(List(Node)) {
  use size <- qcheck.bind(qcheck.bounded_int(2, 7))
  int.range(from: 0, to: size, with: [], run: fn(drawn, index) {
    [index, ..drawn]
  })
  |> list.reverse
  |> list.fold(qcheck.return([]), fn(drawn, index) {
    qcheck.map2(drawn, node(index), fn(nodes, node) {
      list.append(nodes, [node])
    })
  })
}

/// A generated family over the shared family.
type Family {
  Family(world: World, ids: List(String), nodes: List(Node))
}

pub fn only_a_parent_or_starter_acts_and_a_cancel_stops_what_is_beneath_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let home = scratch.directory("agents-control-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  albedo_property.run(40, generated(), fn(nodes) {
    let family = build(host, home, nodes)
    let pairs =
      list.flat_map(family.ids, fn(caller) {
        list.map(family.ids, fn(target) { #(caller, target) })
      })
    list.each(pairs, fn(pair) { check_pair(family, pair.0, pair.1) })
    list.each(family.ids, fn(caller) { check_cancel_all(family, caller) })
  })
  runtime.stop(host)
}

fn check_pair(family: Family, caller: String, target: String) -> Nil {
  let allowed = owns(family, caller, target)
  let what = fn(op) {
    op
    <> " by "
    <> caller
    <> " on "
    <> target
    <> " in "
    <> string.inspect(family.nodes)
  }
  // switch
  let got =
    call(family.world, caller, "agents.switch", [
      #("id", json.string(target)),
      #("model", json.string("m")),
      #("tier", json.string("fast")),
    ])
  let asked = drain(family.world)
  case allowed {
    True -> {
      let assert Ok(_) = got as what("switch")
      assert asked == [control.Switch(caller, target, "m", Some("fast"))]
        as what("switch")
    }
    False -> {
      let assert Error(_) = got as what("switch")
      assert asked == [] as what("switch")
    }
  }
  // cancel, alone and with the tree
  check_cancellation(family, caller, target, allowed, what)
  // close
  let got =
    call(family.world, caller, "agents.close", [#("id", json.string(target))])
  let asked = drain(family.world)
  case allowed {
    True -> {
      let assert Ok(_) = got as what("close")
      assert asked == [control.Close(target)] as what("close")
    }
    False -> {
      let assert Error(_) = got as what("close")
      assert asked == [] as what("close")
    }
  }
}

fn check_cancellation(
  family: Family,
  caller: String,
  target: String,
  allowed: Bool,
  what: fn(String) -> String,
) -> Nil {
  list.each([False, True], fn(tree) {
    let got =
      call(family.world, caller, "agents.cancel", [
        #("id", json.string(target)),
        #("tree", json.bool(tree)),
      ])
    let asked = drain(family.world)
    let name = what("cancel tree=" <> string.inspect(tree))
    case allowed {
      True -> {
        let stopped = stops(asked)
        assert list.length(stopped) == list.length(asked) as name
        let expected = case tree {
          False -> [target]
          True -> [target, ..beneath(family, target)]
        }
        assert list.sort(stopped, string.compare)
          == list.sort(expected, string.compare)
          as name
        assert parents_first(family, stopped) as name
        let assert Ok(answer) = got as name
        assert json.to_string(answer) == running_in(family, stopped) as name
      }
      False -> {
        let assert Error(_) = got as name
        assert asked == [] as name
      }
    }
  })
}

fn check_cancel_all(family: Family, caller: String) -> Nil {
  list.each([False, True], fn(tree) {
    let got =
      call(family.world, caller, "agents.cancel_all", [
        #("tree", json.bool(tree)),
      ])
    let asked = drain(family.world)
    let name =
      "cancel_all tree="
      <> string.inspect(tree)
      <> " by "
      <> caller
      <> " in "
      <> string.inspect(family.nodes)
    let children = children_of(family, caller)
    let expected = case tree {
      False -> children
      True ->
        list.flat_map(children, fn(child) { [child, ..beneath(family, child)] })
    }
    let stopped = stops(asked)
    assert list.sort(stopped, string.compare)
      == list.sort(expected, string.compare)
      as name
    assert parents_first(family, stopped) as name
    let assert Ok(answer) = got as name
    assert json.to_string(answer) == running_in(family, stopped) as name
  })
}

// ---- the oracle -------------------------------------------------------------

fn index_of(family: Family, id: String) -> Int {
  let assert Ok(index) =
    list.index_map(family.ids, fn(each, index) { #(each, index) })
    |> list.key_find(id)
  index
}

fn node_of(family: Family, id: String) -> Node {
  let assert Ok(node) =
    list.drop(family.nodes, index_of(family, id)) |> list.first
  node
}

fn id_of(family: Family, index: Int) -> String {
  let assert Ok(id) = list.drop(family.ids, index) |> list.first
  id
}

fn owns(family: Family, caller: String, target: String) -> Bool {
  case node_of(family, target).kind {
    ChildOf(parent) | PeerOf(parent) -> id_of(family, parent) == caller
    Root -> False
  }
}

fn children_of(family: Family, parent: String) -> List(String) {
  family.ids
  |> list.filter(fn(id) {
    case node_of(family, id).kind {
      ChildOf(index) -> id_of(family, index) == parent
      _ -> False
    }
  })
}

/// Every session beneath `id` through children (not peers it started).
fn beneath(family: Family, id: String) -> List(String) {
  list.flat_map(children_of(family, id), fn(child) {
    [child, ..beneath(family, child)]
  })
}

/// No session is stopped before its parent, when both are stopped.
fn parents_first(family: Family, stopped: List(String)) -> Bool {
  let at =
    list.index_map(stopped, fn(id, index) { #(id, index) }) |> dict.from_list
  list.all(stopped, fn(id) {
    case node_of(family, id).kind {
      ChildOf(parent) ->
        case dict.get(at, id_of(family, parent)), dict.get(at, id) {
          Ok(before), Ok(after) -> before < after
          _, _ -> True
        }
      _ -> True
    }
  })
}

fn running_in(family: Family, stopped: List(String)) -> String {
  stopped
  |> list.filter(fn(id) { node_of(family, id).running })
  |> json.array(json.string)
  |> json.to_string
}

fn stops(asked: List(control.Op)) -> List(String) {
  list.filter_map(asked, fn(op) {
    case op {
      control.Stop(session) -> Ok(session)
      _ -> Error(Nil)
    }
  })
}

// ---- the world --------------------------------------------------------------

fn build(host: runtime.Runtime, home: String, nodes: List(Node)) -> Family {
  let ledger = runtime.ledger(host)
  let run = int.to_string(int.random(1_000_000_000))
  let ids =
    list.index_fold(nodes, [], fn(ids, node, index) {
      let id = "agents-" <> run <> "-" <> int.to_string(index)
      let info = info(id, home)
      case node.kind {
        Root | PeerOf(_) -> {
          let assert Ok(_) = conversation.create(ledger, info)
          Nil
        }
        ChildOf(parent) -> {
          let assert Ok(parent) = list.drop(ids, parent) |> list.first
          let assert Ok(_) =
            conversation.create_child(
              ledger,
              info,
              parent,
              "kid" <> int.to_string(index),
              "",
              None,
              None,
            )
          Nil
        }
      }
      case node.kind {
        PeerOf(starter) -> {
          let assert Ok(starter) = list.drop(ids, starter) |> list.first
          let assert Ok(_) =
            store_fixture.write(
              ledger,
              "UPDATE sessions SET started_by=? WHERE id=?",
              [
                sqlight.text(starter),
                sqlight.text(id),
              ],
            )
          Nil
        }
        _ -> Nil
      }
      list.append(ids, [id])
    })
  let running =
    list.zip(ids, nodes)
    |> list.map(fn(pair) { #(pair.0, { pair.1 }.running) })
    |> dict.from_list
  Family(World(host, process.new_subject(), running), ids, nodes)
}

fn info(id: String, workspace: String) -> session_info.Info {
  session_info.Info(
    id,
    "agent",
    workspace,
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
  )
}

/// Runs one agents method as `caller`, the way the kernel binding asks it.
fn call(
  world: World,
  caller: String,
  method: String,
  args: List(#(String, json.Json)),
) -> Result(json.Json, #(String, String)) {
  call_as(context(world, caller), method, args)
}

fn call_as(
  ctx: host.Context,
  method: String,
  args: List(#(String, json.Json)),
) -> Result(json.Json, #(String, String)) {
  let assert Ok(route) =
    agents_extension.extension().plugins
    |> list.find_map(fn(plugin) {
      case plugin {
        extension.ToolPlugin(contribution) ->
          list.key_find(contribution.routes, "agents")
        _ -> Error(Nil)
      }
    })
  let assert Ok(arguments) =
    json.parse(json.to_string(json.object(args)), decode.dynamic)
  route(ctx, method, arguments)
}

fn context(world: World, caller: String) -> host.Context {
  let running = world.running
  host.Context(
    inbox.extension_inbox(),
    mail.letters(),
    caller,
    "/work",
    [],
    fn() { Error("unused") },
    worktree.capability([], []),
    [],
    fn(_) { Nil },
    fn(_, _, _) { Error("no shell output") },
    fn(_, _, _) { Error("no mail") },
    fn(_, _, _) { Ok(None) },
    fn(_, _) { Ok(None) },
    command_context(caller),
    coordinator(world.asked, running),
    fn(_, _) { Error("no cell media") },
    sdk_kernel.Resources(recorded: fn(_) { Ok(dict.new()) }),
    worktree.origins(),
    peers.empty(),
    fn(_, _, _) { Nil },
    storage.host(runtime.ledger(world.host)),
    fn() { Error(Nil) },
  )
}

fn command_context(caller: String) -> command.Context {
  command.Context(fn(_) { Ok(command.JsonState(json.null())) }, caller, fn() {
    Error(Nil)
  })
}

/// A coordinator that records each op and answers as a session in the
/// generated state would.
fn coordinator(
  asked: Subject(control.Op),
  running: Dict(String, Bool),
) -> control.Control {
  fn(op) {
    process.send(asked, op)
    case op {
      control.Stop(session) ->
        Ok(control.Stopped(dict.get(running, session) == Ok(True)))
      control.Close(_) -> Ok(control.Closed)
      control.Switch(model:, ..) -> Ok(control.Switched(model, False))
      control.Running(session) ->
        Ok(control.RunningState(dict.get(running, session) == Ok(True)))
      _ -> Error("not asked of this test")
    }
  }
}

fn drain(world: World) -> List(control.Op) {
  drain_from(world.asked, [])
}

fn drain_from(
  asked: Subject(control.Op),
  got: List(control.Op),
) -> List(control.Op) {
  case process.receive(asked, 0) {
    Ok(op) -> drain_from(asked, [op, ..got])
    Error(Nil) -> list.reverse(got)
  }
}

pub fn remote_children_inherit_the_target_but_never_a_local_checkout_test() -> Nil {
  let home = scratch.directory("agents-remote-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let target = "iroh://" <> string.repeat("ab", 32) <> "/work "
  let assert Ok(_) = conversation.create(ledger, info("lead", home))
  let spawn = fn(parent, id, cwd, verifier) {
    conversation.create_child(
      ledger,
      info(id, cwd),
      parent,
      id,
      verifier,
      None,
      None,
    )
  }
  let assert Error(_) = spawn("lead", "worker", target, "true")
  let assert Ok(#(worker, _)) = spawn("lead", "worker", target, "")
  assert worker.cwd == target
  let assert Error(_) = spawn("worker", "helper", "", "true")
  let assert Ok(#(helper, _)) = spawn("worker", "helper", "", "")
  assert helper.cwd == target

  let world = World(host, process.new_subject(), dict.new())
  let ctx = context(world, "worker")
  let trees =
    checkout.Worktrees(..ctx.worktrees, get: fn(_, _, _) {
      panic as "looked up a local worktree for a remote agent"
    })
  let ctx = host.Context(..ctx, worktrees: trees)
  let args = [
    #("name", json.string("scout")),
    #("model", json.string("m")),
    #("task", json.string("look around")),
  ]
  let worktree = #("worktree", json.string("local"))
  let cwd = #("cwd", json.string(target))
  let assert Error(_) = call_as(ctx, "agents.spawn", [worktree, ..args])
  let assert Error(_) = call_as(ctx, "agents.start", [worktree, cwd, ..args])
  assert drain(world) == []
  let _ = call_as(ctx, "agents.spawn", [cwd, ..args])
  let _ = call_as(ctx, "agents.start", [cwd, ..args])
  let assert [control.Spawn(cwd: child, ..), control.Start(cwd: peer, ..)] =
    drain(world)
  assert child == target
  assert peer == target
  runtime.stop(host)
}

/// A child's verifier gates what it tells its parent: while the command
/// fails, the agents hook refuses `mail.submit` to the parent, but not mail
/// to a sibling nor a report marked `blocker`; once the command exits 0 the
/// submission goes through. Only the parent may replace or clear the
/// verifier, a blank one is refused, and a cleared one gates nothing.
pub fn a_verifier_gates_mail_to_the_parent_until_it_passes_test() -> Nil {
  let home = scratch.directory("agents-verifier-")
  let workspace = scratch.directory("agents-verifier-workspace-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.create(ledger, info("lead", workspace))
  let assert Ok(_) =
    conversation.create_child(
      ledger,
      info("worker", workspace),
      "lead",
      "worker",
      "test -f gate-passed",
      None,
      None,
    )
  let assert Ok(_) =
    conversation.create_child(
      ledger,
      info("buddy", workspace),
      "lead",
      "buddy",
      "",
      None,
      None,
    )
  let world = World(host, process.new_subject(), dict.new())
  let submit = fn(to: String, blocker: Bool) {
    let arguments =
      json.object([
        #("to", json.string(to)),
        #("text", json.string("done")),
        #("blocker", json.bool(blocker)),
      ])
      |> json.to_string
    let verdict =
      verifier_hook(world, "worker", workspace)(
        hook.Calling(hook.Call("call", "mail.submit", arguments, None)),
      )
    option.is_none(verdict.block)
  }

  assert !submit("parent", False)
  assert submit("buddy", False)
  assert submit("parent", True)
  let assert Ok(Nil) =
    albedo_file.write_private(workspace <> "/gate-passed", <<"ready">>)
  assert submit("parent", False)

  let set = fn(caller: String, command: json.Json) {
    call(world, caller, "agents.set_verifier", [
      #("id", json.string("worker")),
      #("command", command),
    ])
  }
  let assert Error(_) = set("buddy", json.string("true"))
  let assert Error(_) = set("worker", json.string("true"))
  let assert Error(_) = set("lead", json.string("  "))
  assert submit("parent", False)
  let assert Ok(_) = set("lead", json.string("exit 1"))
  assert !submit("parent", False)
  assert submit("parent", True)

  let assert Ok(_) = set("lead", json.string("true"))
  let assert Ok(current) =
    store.query(ledger, session_configuration.read_in(_, "worker"))
  let version =
    session_configuration.Version(current.revision, current.family.revision)
  let assert Ok(_) =
    session_workspace.record(
      ledger,
      session_workspace.Request("worker", version, "box:/work"),
    )
  assert !submit("parent", False)
  let assert Error(_) = set("lead", json.string("true"))
  let assert Ok(_) = set("lead", json.null())
  assert submit("parent", False)
  assert drain(world) == []
  runtime.stop(host)
}

/// The agents extension's hook, prepared for `session` as the runtime
/// prepares it.
fn verifier_hook(
  world: World,
  session: String,
  workspace: String,
) -> fn(hook.Event) -> hook.Verdict {
  let storage = storage.host(runtime.ledger(world.host))
  let assert Ok(prepare) =
    agents_extension.extension().plugins
    |> list.find_map(fn(plugin) {
      case plugin {
        extension.ManagedPlugin(prepare:) -> Ok(prepare)
        _ -> Error(Nil)
      }
    })
  let assert Ok(managed) =
    prepare(extension.Preparation(
      extension.preparation_owner(process.self()),
      [],
      mail.letters(),
      session,
      workspace,
      fn() { Ok(None) },
      fn() { Error(Nil) },
      fn() { Ok(capabilities.unscoped()) },
      fn() { Ok(workspace) },
      fn(_) { Ok(#("", [])) },
      verifier_hosts(),
      worktree.capability([], []),
      worktree.origins(),
      storage,
    ))
  let assert Some(ask) = managed.hook
  fn(event) { ask(hook.Context(session, workspace, storage), event) }
}

fn verifier_hosts() -> hosts.Hosts {
  hosts.Hosts(
    observe: fn(target, _) {
      hosts.Observation(target, "ready", None, None, None, None)
    },
    exists: fn(_, _) { Ok(True) },
    workspace: fn(_) { Error(location.Unavailable("host")) },
  )
}

/// A session `agents.sessions` may list: a root or a child of an earlier
/// root, open or closed, in one of two workspaces.
type Listed {
  Listed(root: Option(Int), closed: Bool, second: Bool)
}

type Listing {
  Listing(
    sessions: List(Listed),
    open_only: Bool,
    top_level_only: Bool,
    second: Bool,
    offset: Int,
    limit: Int,
  )
}

fn listing() -> Generator(Listing) {
  use size <- qcheck.bind(qcheck.bounded_int(1, 9))
  let sessions =
    int.range(from: 0, to: size, with: [], run: fn(drawn, index) {
      [index, ..drawn]
    })
    |> list.reverse
    |> list.fold(qcheck.return([]), fn(drawn, index) {
      let root = case index {
        0 -> qcheck.return(None)
        _ ->
          qcheck.from_generators(qcheck.return(None), [
            qcheck.map(qcheck.bounded_int(0, index - 1), Some),
          ])
      }
      qcheck.map2(
        drawn,
        qcheck.map3(root, qcheck.bool(), qcheck.bool(), Listed),
        fn(sessions, session) { list.append(sessions, [session]) },
      )
    })
    // A child hangs under a root only, so no family passes the depth limit.
    |> qcheck.map(fn(sessions) {
      list.map(sessions, fn(session: Listed) {
        case session.root {
          Some(root) ->
            case list.drop(sessions, root) |> list.first {
              Ok(Listed(root: None, ..)) -> session
              _ -> Listed(..session, root: None)
            }
          None -> session
        }
      })
    })
  use sessions <- qcheck.bind(sessions)
  use #(open_only, top_level_only) <- qcheck.bind(qcheck.tuple2(
    qcheck.bool(),
    qcheck.bool(),
  ))
  use second <- qcheck.bind(qcheck.bool())
  use #(offset, limit) <- qcheck.map(qcheck.tuple2(
    qcheck.bounded_int(0, 10),
    qcheck.bounded_int(1, 4),
  ))
  Listing(sessions, open_only, top_level_only, second, offset, limit)
}

/// `agents.sessions` with no query lists exactly the sessions its filters
/// keep, and a page is that listing's slice: the filters narrow the rows
/// before `offset` and `limit` cut them, so closed sessions or children
/// ahead of the open roots cannot empty or shorten a page.
pub fn listed_sessions_are_filtered_before_they_are_paged_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let home = scratch.directory("agents-listing-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let world = World(host, process.new_subject(), dict.new())
  albedo_property.run(40, listing(), fn(case_) {
    let run = int.to_string(int.random(1_000_000_000))
    let workspace = fn(second) {
      home
      <> "/"
      <> run
      <> case second {
        True -> "-b"
        False -> "-a"
      }
    }
    let ids =
      list.index_map(case_.sessions, fn(_, index) {
        "listed-" <> run <> "-" <> int.to_string(index)
      })
    seed_listing(ledger, ids, case_.sessions, workspace)
    let kept =
      list.zip(ids, case_.sessions)
      |> list.filter(fn(pair) {
        let #(_, session) = pair
        session.second == case_.second
        && { !case_.open_only || !session.closed }
        && { !case_.top_level_only || option.is_none(session.root) }
      })
      |> list.map(fn(pair) { pair.0 })
    let page = fn(offset, limit) {
      let assert Ok(found) =
        call(world, "listed-caller", "agents.sessions", [
          #("query", json.string("")),
          #("cwd", json.string(workspace(case_.second))),
          #("limit", json.int(limit)),
          #("offset", json.int(offset)),
          #("open_only", json.bool(case_.open_only)),
          #("top_level_only", json.bool(case_.top_level_only)),
        ])
      let assert Ok(ids) =
        json.parse(
          json.to_string(found),
          decode.list(decode.at(["id"], decode.string)),
        )
      ids
    }
    let all = page(0, 100)
    let what = string.inspect(case_)
    assert list.sort(all, string.compare) == list.sort(kept, string.compare)
      as what
    assert page(case_.offset, case_.limit)
      == all |> list.drop(case_.offset) |> list.take(case_.limit)
      as what
  })
  runtime.stop(host)
}

fn seed_listing(
  ledger: store.Store,
  ids: List(String),
  sessions: List(Listed),
  workspace: fn(Bool) -> String,
) -> Nil {
  list.zip(ids, sessions)
  |> list.each(fn(pair) {
    let #(id, session) = pair
    let info = info(id, workspace(session.second))
    case session.root {
      None -> {
        let assert Ok(_) = conversation.create(ledger, info)
        Nil
      }
      Some(root) -> {
        let assert Ok(parent) = list.drop(ids, root) |> list.first
        let assert Ok(_) =
          conversation.create_child(ledger, info, parent, id, "", None, None)
        Nil
      }
    }
  })
  // Closed only once every child exists: a closed parent takes no more.
  list.zip(ids, sessions)
  |> list.each(fn(pair) {
    let #(id, session) = pair
    let sql = case session.root {
      None -> "UPDATE sessions SET peer_closed_at=1 WHERE id=?"
      Some(_) -> "UPDATE session_family SET closed_at=1 WHERE session=?"
    }
    case session.closed {
      True -> {
        let assert Ok(_) = store_fixture.write(ledger, sql, [sqlight.text(id)])
        Nil
      }
      False -> Nil
    }
  })
}

/// Child snapshots include the active provider error, backoff timestamp, and
/// retry attempt when a child is backing off, and null otherwise.
pub fn children_snapshot_exposes_retry_status_test() -> Nil {
  let home = scratch.directory("agents-retry-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  let family =
    build(host, home, [
      Node(Root, True),
      Node(ChildOf(0), True),
      Node(ChildOf(0), True),
    ])
  let assert [lead, retrying, ready] = family.ids
  let ctx = context(family.world, lead)
  let retry_control = fn(op) {
    case op {
      control.Running(id) if id == retrying -> {
        process.send(family.world.asked, op)
        Ok(
          control.Retrying(control.RetryStatus(
            attempt: 4,
            error: "provider unavailable: 503",
            retry_at_ms: 1_700_000_002_000,
          )),
        )
      }
      _ -> ctx.control(op)
    }
  }
  let host_ctx = host.Context(..ctx, control: retry_control)
  let assert Ok(got) = call_as(host_ctx, "agents.children", [])
  assert list.length(drain(family.world)) == 2
  // Existing SDK callers ask only whether a turn is active.
  assert control.running(retry_control, retrying)
  let child_decoder = {
    use id <- decode.field("id", decode.string)
    use running <- decode.field("running", decode.bool)
    use retry_error <- decode.field(
      "retry_error",
      decode.optional(decode.string),
    )
    use retry_at_ms <- decode.field("retry_at_ms", decode.optional(decode.int))
    use retry_attempt <- decode.field(
      "retry_attempt",
      decode.optional(decode.int),
    )
    decode.success(#(id, running, retry_error, retry_at_ms, retry_attempt))
  }
  let assert Ok(children) =
    json.parse(json.to_string(got), decode.list(child_decoder))
  assert list.contains(children, #(
    retrying,
    True,
    Some("provider unavailable: 503"),
    Some(1_700_000_002_000),
    Some(4),
  ))
  assert list.contains(children, #(ready, True, None, None, None))
  runtime.stop(host)
  scratch.cleanup(home)
}
