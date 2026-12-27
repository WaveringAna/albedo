//// The LCM summary graph follows forks and rewinds of its transcript,
//// checked against a model of the graph over generated sequences of turns,
//// leaves, merges, pending memories, forks and rewinds. Catches a fork that
//// copies a node reaching past its checkpoint, loses a complete child of a
//// node that does not survive, or drops the pending memories it keeps; a
//// rewind that leaves a node, a pending memory or the cursor past the cut;
//// and an archive that differs from the session it copied. The graph follows
//// the transcript inside the history transaction, through the `lcm-memory`
//// follower, so the runtime's own followers run here without a daemon.

import albedo/assembly/composition/extensions
import albedo/records/history/conversation
import albedo/records/history/history
import albedo/records/storage/sessions/family as core_family
import albedo/runtime
import albedo_ext_lcm/extension as lcm_extension
import albedo_ext_lcm/memory
import albedo_lcm as lcm
import albedo_lcm/graph
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import qcheck

type Op {
  Append
  /// The next `count` units after the cursor become leaves, one each.
  Leaves(count: Int)
  /// The oldest `count` frontier nodes merge under one parent.
  Merge(count: Int)
  /// A memory formed ahead of need over the next `count` units.
  Pending(count: Int)
  /// Fork keeping the units through `unit`, picked modulo the units.
  Fork(unit: Int)
  /// Rewind to before the user message of `unit`, picked modulo the units.
  Rewind(unit: Int)
}

/// A round grows the session, its pending memories and its graph, then may fork or rewind it, so
/// cuts land inside merged nodes and pending memories often.
fn round_generator() -> qcheck.Generator(List(Op)) {
  let maybe = fn(generator) {
    qcheck.option_from(generator)
    |> qcheck.map(fn(op) {
      option.map(op, fn(op) { [op] }) |> option.unwrap([])
    })
  }
  use appends <- qcheck.bind(qcheck.bounded_int(1, 3))
  use leaves <- qcheck.bind(qcheck.bounded_int(1, 3))
  use merge <- qcheck.bind(maybe(qcheck.map(qcheck.bounded_int(2, 3), Merge)))
  use pending <- qcheck.bind(
    maybe(qcheck.map(qcheck.bounded_int(1, 3), Pending)),
  )
  use more <- qcheck.bind(qcheck.bounded_int(0, 1))
  use cut <- qcheck.map(
    maybe(
      qcheck.from_generators(qcheck.map(qcheck.bounded_int(0, 7), Fork), [
        qcheck.map(qcheck.bounded_int(0, 7), Rewind),
      ]),
    ),
  )
  list.flatten([
    list.repeat(Append, appends),
    pending,
    [Leaves(leaves)],
    merge,
    list.repeat(Append, more),
    cut,
  ])
}

fn ops_generator() -> qcheck.Generator(List(Op)) {
  qcheck.generic_list(round_generator(), qcheck.bounded_int(1, 4))
  |> qcheck.map(list.flatten)
}

/// A summary over units `first..last` (indices into the session's units),
/// and the summaries of the nodes it merged.
type Node {
  Node(
    summary: String,
    depth: Int,
    first: Int,
    last: Int,
    children: List(String),
  )
}

type Model {
  Model(units: Int, nodes: List(Node), pending: List(#(String, Int, Int)))
}

/// The nodes no surviving node merged, oldest first.
fn frontier(nodes: List(Node)) -> List(String) {
  let claimed = list.flat_map(nodes, fn(node) { node.children })
  nodes
  |> list.filter(fn(node) { !list.contains(claimed, node.summary) })
  |> list.sort(fn(a, b) { int.compare(a.first, b.first) })
  |> list.map(fn(node) { node.summary })
}

/// The last unit a leaf covers, or -1.
fn cursor(nodes: List(Node)) -> Int {
  list.fold(nodes, -1, fn(highest, node) {
    case node.depth {
      0 -> int.max(highest, node.last)
      _ -> highest
    }
  })
}

/// What survives keeping the units before `kept`: a node or memory whose
/// whole span is kept.
fn keep(model: Model, kept: Int) -> Model {
  Model(
    units: kept,
    nodes: list.filter(model.nodes, fn(node) { node.last < kept }),
    pending: list.filter(model.pending, fn(memory) { memory.2 < kept }),
  )
}

// The system under test ----------------------------------------------------

fn host() -> runtime.Runtime {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(
        [
          memory.extension(),
          lcm_extension.configured_extension(lcm.Config(Some(2000), Some(90), 1)),
        ],
        ["lcm-memory", "coding-lcm"],
      ),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info("live"))
  host
}

fn info(id: String) -> conversation.Info {
  session_info.Info(
    id,
    "new session",
    "/tmp",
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

fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}

/// Each unit's user and assistant rows.
fn units(ledger: store.Store, session: String) -> List(#(Int, Int)) {
  let assert Ok(rows) = conversation.load_sources(ledger, session)
  pairs(list.map(rows, fn(row: transcript.SourcedEntry) { row.source.seq }))
}

fn pairs(seqs: List(Int)) -> List(#(Int, Int)) {
  case seqs {
    [user, assistant, ..rest] -> [#(user, assistant), ..pairs(rest)]
    _ -> []
  }
}

fn unit_of(units: List(#(Int, Int)), seq: Int) -> Int {
  let assert Ok(#(_, index)) =
    list.index_map(units, fn(unit, index) { #(unit, index) })
    |> list.find(fn(entry) { entry.0.1 == seq })
  index
}

/// The graph of `session` as the model spells it: frontier summaries,
/// pending memories by unit, and the cursor's unit.
fn observed(
  ledger: store.Store,
  session: String,
) -> #(List(String), List(#(String, Int, Int)), Int) {
  let units = units(ledger, session)
  let lcm = lcm_storage(ledger)
  let assert Ok(frontier) = graph.frontier(lcm, session)
  let assert Ok(pending) = graph.pending(lcm, session)
  let assert Ok(last) = graph.last_seq(lcm, session)
  #(
    list.map(frontier, fn(node) { node.summary }),
    list.map(pending, fn(memory) {
      #(
        memory.summary,
        first_unit(units, memory.first_seq),
        unit_of(units, memory.last_seq),
      )
    }),
    case last {
      0 -> -1
      seq -> unit_of(units, seq)
    },
  )
}

fn first_unit(units: List(#(Int, Int)), seq: Int) -> Int {
  let assert Ok(#(_, index)) =
    list.index_map(units, fn(unit, index) { #(unit, index) })
    |> list.find(fn(entry) { entry.0.0 == seq })
  index
}

fn expected(model: Model) -> #(List(String), List(#(String, Int, Int)), Int) {
  #(frontier(model.nodes), model.pending, cursor(model.nodes))
}

fn step(host: runtime.Runtime, model: Model, op: Op, index: Int) -> Model {
  let ledger = runtime.ledger(host)
  let lcm = lcm_storage(ledger)
  let name = fn(kind) { kind <> "-" <> int.to_string(index) }
  let seqs = units(ledger, "live")
  let at = fn(unit) {
    let assert Ok(pair) = list.drop(seqs, unit) |> list.first
    pair
  }
  case op {
    Append -> {
      let n = int.to_string(index)
      let assert Ok(_) =
        conversation.commit_from(
          ledger,
          "live",
          [types.User("question " <> n), types.Assistant("answer " <> n)],
          session_info.Idle,
          Some("provider"),
        )
      Model(..model, units: model.units + 1)
    }
    Leaves(count) -> leaves_step(model, lcm, name, at, count)
    Merge(count) -> merge_step(model, lcm, name, count)
    Pending(count) -> pending_step(model, lcm, name, at, count)
    Fork(unit) -> fork_step(host, model, ledger, name, at, unit)
    Rewind(unit) -> rewind_step(host, model, ledger, name, at, unit)
  }
}

fn leaves_step(
  model: Model,
  lcm: storage.Storage,
  name: fn(String) -> String,
  at: fn(Int) -> #(Int, Int),
  count: Int,
) -> Model {
  let from = cursor(model.nodes) + 1
  let count = int.min(count, model.units - from)
  case count > 0 {
    False -> model
    True -> {
      let leaves =
        list.map(range(from, count), fn(unit) {
          Node(name("leaf") <> "." <> int.to_string(unit), 0, unit, unit, [])
        })
      let assert Ok(_) =
        graph.save_leaves(
          lcm,
          "live",
          list.map(leaves, fn(leaf) {
            graph.Leaf(
              at(leaf.first).0,
              at(leaf.last).1,
              leaf.summary,
              False,
              None,
            )
          }),
        )
      Model(..model, nodes: list.append(model.nodes, leaves))
    }
  }
}

fn merge_step(
  model: Model,
  lcm: storage.Storage,
  name: fn(String) -> String,
  count: Int,
) -> Model {
  let assert Ok(nodes) = graph.frontier(lcm, "live")
  case list.length(nodes) >= count {
    False -> model
    True -> {
      let children = list.take(nodes, count)
      let summary = name("node")
      let assert Ok(_) =
        graph.save_parent(lcm, "live", children, summary, False, None)
      let spans =
        list.filter(model.nodes, fn(node) {
          list.any(children, fn(child) { child.summary == node.summary })
        })
      let first =
        list.fold(spans, model.units, fn(low, n) { int.min(low, n.first) })
      let last = list.fold(spans, -1, fn(high, n) { int.max(high, n.last) })
      let depth =
        list.fold(spans, 0, fn(high, n) { int.max(high, n.depth) }) + 1
      Model(
        ..model,
        nodes: list.append(model.nodes, [
          Node(
            summary,
            depth,
            first,
            last,
            list.map(children, fn(child) { child.summary }),
          ),
        ]),
      )
    }
  }
}

fn pending_step(
  model: Model,
  lcm: storage.Storage,
  name: fn(String) -> String,
  at: fn(Int) -> #(Int, Int),
  count: Int,
) -> Model {
  let from =
    list.fold(model.pending, cursor(model.nodes), fn(high, memory) {
      int.max(high, memory.2)
    })
    + 1
  let last = int.min(model.units - 1, from + count - 1)
  case last >= from {
    False -> model
    True -> {
      let summary = name("memory")
      let assert Ok(_) =
        graph.save_pending(
          lcm,
          "live",
          at(from).0,
          at(last).1,
          summary,
          False,
          None,
        )
      Model(
        ..model,
        pending: list.append(model.pending, [#(summary, from, last)]),
      )
    }
  }
}

fn fork_step(
  host: runtime.Runtime,
  model: Model,
  ledger: store.Store,
  name: fn(String) -> String,
  at: fn(Int) -> #(Int, Int),
  unit: Int,
) -> Model {
  case model.units {
    0 -> model
    units -> {
      let unit = unit % units
      let branch = name("branch")
      let assert Ok(_) =
        history.fork(
          ledger,
          runtime.followers(host),
          "live",
          branch,
          at(unit).1,
        )
      observed(ledger, branch)
      |> should.equal(expected(keep(model, unit + 1)))
      model
    }
  }
}

fn rewind_step(
  host: runtime.Runtime,
  model: Model,
  ledger: store.Store,
  name: fn(String) -> String,
  at: fn(Int) -> #(Int, Int),
  unit: Int,
) -> Model {
  case model.units {
    0 -> model
    units -> {
      let unit = unit % units
      let archive = name("archive")
      let assert Ok(_) =
        history.rewind(
          ledger,
          runtime.followers(host),
          "live",
          archive,
          at(unit).0,
          None,
          None,
        )
      observed(ledger, archive) |> should.equal(expected(model))
      keep(model, unit)
    }
  }
}

fn range(from: Int, count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { from + index })
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn the_graph_follows_forks_and_rewinds_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use ops <- albedo_property.run(40, ops_generator())
  let host = host()
  list.index_fold(ops, Model(0, [], []), fn(model, op, index) {
    let model = step(host, model, op, index)
    observed(runtime.ledger(host), "live") |> should.equal(expected(model))
    model
  })
  runtime.stop(host)
}

/// The rounds put a fork or a rewind after a merge often enough for the
/// gate's budget to cut through merged nodes.
pub fn the_generator_cuts_after_merges_test() -> Nil {
  let #(cases, _) = qcheck.generate(ops_generator(), 400, qcheck.seed(1))
  list.count(cases, fn(ops) {
    let #(_, after) =
      list.split_while(ops, fn(op) {
        case op {
          Merge(_) -> False
          _ -> True
        }
      })
    list.any(after, fn(op) {
      case op {
        Rewind(_) | Fork(_) -> True
        _ -> False
      }
    })
  })
  |> fn(count) { { count >= 150 } |> should.be_true }
}
