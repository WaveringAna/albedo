//// A session family against a tree model.
////
//// Defects: a child admitted past the depth or open-children limit, or
//// under a name its siblings already use (closed ones included); a closed
//// child still counted against the limit; a leaf deletion that captures a
//// parent with children; a deletion claim that overlaps another, misses a
//// descendant, or captures a session outside the subtree; a child admitted
//// under a claimed session; a released claim that leaves sessions claimed.
//// The rules are robot-docs/agent-sessions.md and `family`'s docs. The
//// model is a list of nodes with parents; the owner is `family` over a real
//// store, so the SQL that walks the tree is what is checked.

import albedo/platform/refusal
import albedo/platform/settings/family_limits
import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/runtime
import albedo/session/session_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/store
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import qcheck.{type Generator}

type Op {
  /// Spawn a child named `name` under the `parent`-th node.
  Spawn(parent: Int, name: Int)
  Close(node: Int)
  /// Claim the `node`-th node, or its whole subtree, for deletion.
  Claim(node: Int, subtree: Bool)
  /// Release the `claim`-th held claim.
  Release(claim: Int)
}

type Node {
  Node(
    id: String,
    parent: Option(String),
    name: String,
    depth: Int,
    closed: Bool,
  )
}

type Model {
  Model(
    limits: family_limits.Limits,
    nodes: List(Node),
    /// Held claims: token and the ids each captured.
    claims: List(#(String, List(String))),
    next: Int,
  )
}

fn op() -> Generator(Op) {
  let index = qcheck.bounded_int(0, 7)
  qcheck.from_generators(qcheck.map2(index, qcheck.bounded_int(0, 2), Spawn), [
    qcheck.map2(index, qcheck.bounded_int(0, 2), Spawn),
    qcheck.map2(index, qcheck.bounded_int(0, 2), Spawn),
    qcheck.map(index, Close),
    qcheck.map2(index, qcheck.bool(), Claim),
    qcheck.map(index, Release),
  ])
}

fn ops() -> Generator(List(Op)) {
  qcheck.generic_list(op(), qcheck.bounded_int(4, 24))
}

fn nth(items: List(a), index: Int) -> Result(a, Nil) {
  case items {
    [] -> Error(Nil)
    _ ->
      list.drop(items, index % list.length(items))
      |> list.first
  }
}

fn children(model: Model, id: String) -> List(Node) {
  list.filter(model.nodes, fn(node) { node.parent == Some(id) })
}

fn subtree(model: Model, id: String) -> List(String) {
  [
    id,
    ..list.flat_map(children(model, id), fn(child) { subtree(model, child.id) })
  ]
}

fn claimed(model: Model) -> List(String) {
  list.flat_map(model.claims, fn(claim) { claim.1 })
}

/// The expected outcome of `op`, written from the documented rules.
fn step(model: Model, op: Op) -> #(Model, Result(Nil, refusal.Refusal)) {
  case op {
    Spawn(parent, name) -> spawn_child(model, parent, name)
    Close(node) -> {
      let assert Ok(target) = nth(model.nodes, node)
      #(
        Model(
          ..model,
          nodes: list.map(model.nodes, fn(each) {
            case each.id == target.id && each.parent != None {
              True -> Node(..each, closed: True)
              False -> each
            }
          }),
        ),
        Ok(Nil),
      )
    }
    Claim(node, whole) -> claim_nodes(model, node, whole)
    Release(claim) ->
      case nth(model.claims, claim) {
        Error(Nil) -> #(model, Ok(Nil))
        Ok(#(token, _)) -> #(
          Model(
            ..model,
            claims: list.filter(model.claims, fn(each) { each.0 != token }),
          ),
          Ok(Nil),
        )
      }
  }
}

fn spawn_child(
  model: Model,
  parent: Int,
  name: Int,
) -> #(Model, Result(Nil, refusal.Refusal)) {
  let assert Ok(above) = nth(model.nodes, parent)
  let name = "agent" <> int.to_string(name)
  let siblings = children(model, above.id)
  let depth = above.depth + 1
  let open = list.count(siblings, fn(node) { !node.closed })
  case
    list.contains(claimed(model), above.id),
    model.limits.depth,
    model.limits.children,
    list.any(siblings, fn(node) { node.name == name })
  {
    True, _, _, _ -> #(model, Error(refusal.DeletionInProgress))
    _, settings.Limited(deepest), _, _ if depth > deepest -> #(
      model,
      Error(refusal.DepthLimit(deepest)),
    )
    _, _, settings.Limited(most), _ if open >= most -> #(
      model,
      Error(refusal.ChildrenLimit(most)),
    )
    _, _, _, True -> #(model, Error(refusal.ChildAddressTaken(name)))
    _, _, _, False -> {
      let id = "node-" <> int.to_string(model.next)
      #(
        Model(
          ..model,
          nodes: list.append(model.nodes, [
            Node(id, Some(above.id), name, depth, False),
          ]),
          next: model.next + 1,
        ),
        Ok(Nil),
      )
    }
  }
}

fn claim_nodes(
  model: Model,
  node: Int,
  whole: Bool,
) -> #(Model, Result(Nil, refusal.Refusal)) {
  let assert Ok(target) = nth(model.nodes, node)
  let captured = case whole {
    True -> subtree(model, target.id)
    False -> [target.id]
  }
  case
    !whole && children(model, target.id) != [],
    list.any(captured, list.contains(claimed(model), _))
  {
    True, _ -> #(model, Error(refusal.SessionHasChildren))
    _, True -> #(model, Error(refusal.DeletionInProgress))
    False, False -> {
      let token = "claim-" <> int.to_string(model.next)
      #(
        Model(
          ..model,
          claims: list.append(model.claims, [#(token, captured)]),
          next: model.next + 1,
        ),
        Ok(Nil),
      )
    }
  }
}

type World {
  World(ledger: store.Store, claims: Dict(String, family.DeletionClaim))
}

fn info(id: String) -> session_info.Info {
  session_info.Info(
    id,
    id,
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

fn limit() -> Generator(settings.Limit) {
  qcheck.from_generators(qcheck.return(settings.Unlimited), [
    qcheck.map(qcheck.bounded_int(1, 2), settings.Limited),
    qcheck.map(qcheck.bounded_int(1, 2), settings.Limited),
  ])
}

fn case_() -> Generator(#(family_limits.Limits, List(Op))) {
  qcheck.tuple3(limit(), limit(), ops())
  |> qcheck.map(fn(drawn) {
    #(family_limits.Limits(children: drawn.0, depth: drawn.1), drawn.2)
  })
}

fn run(
  world: World,
  model: Model,
  op: Op,
) -> #(World, Result(Nil, refusal.Refusal)) {
  case op {
    Spawn(parent, name) -> {
      let assert Ok(above) = nth(model.nodes, parent)
      let id = "node-" <> int.to_string(model.next)
      // The session row commits first; a refused link leaves it a root the
      // model never names.
      let assert Ok(Nil) = conversation.create(world.ledger, info(id))
      let linked =
        store.query(world.ledger, fn(db) {
          store.transaction_with(db, refusal.Unavailable, fn() {
            family.link_in(
              db,
              id,
              above.id,
              "agent" <> int.to_string(name),
              model.limits,
            )
          })
        })
      #(world, result.replace(linked, Nil))
    }
    Close(node) -> {
      let assert Ok(target) = nth(model.nodes, node)
      let assert Ok(Nil) = family.close(world.ledger, target.id)
      #(world, Ok(Nil))
    }
    Claim(node, whole) -> {
      let assert Ok(target) = nth(model.nodes, node)
      let assert Ok(captured) = conversation.capture(world.ledger, target.id)
      let token = "claim-" <> int.to_string(model.next)
      case
        family.claim_deletion(
          world.ledger,
          family.DeletionRequest(
            target.id,
            captured.configuration.revision,
            captured.family.revision,
            whole,
          ),
          token,
          9_223_372_036_854_775_807,
        )
      {
        Ok(claim) -> #(
          World(..world, claims: dict.insert(world.claims, token, claim)),
          Ok(Nil),
        )
        Error(reason) -> #(world, Error(reason))
      }
    }
    Release(claim) ->
      case nth(model.claims, claim) {
        Error(Nil) -> #(world, Ok(Nil))
        Ok(#(token, _)) -> {
          let assert Ok(held) = dict.get(world.claims, token)
          let assert Ok(Nil) = family.release_deletion(world.ledger, held)
          #(World(..world, claims: dict.delete(world.claims, token)), Ok(Nil))
        }
      }
  }
}

/// Every claim captures exactly its model members, deepest first, and every
/// node's availability follows the held claims.
fn check(world: World, model: Model) -> Nil {
  list.each(model.claims, fn(held) {
    let #(token, members) = held
    let assert Ok(claim) = dict.get(world.claims, token)
    let assert Ok(found) = family.deletion_members(world.ledger, claim, None)
    let depth = fn(id) {
      let assert Ok(node) = list.find(model.nodes, fn(node) { node.id == id })
      node.depth
    }
    let want =
      members
      |> list.map(fn(id) { #(id, depth(id)) })
      |> list.sort(fn(a, b) {
        case int.compare(b.1, a.1) {
          order.Eq -> string.compare(a.0, b.0)
          other -> other
        }
      })
    assert list.map(found, fn(member) { #(member.id, member.depth) }) == want
  })
  let taken = claimed(model)
  list.each(model.nodes, fn(node) {
    let assert Ok(available) =
      store.query(world.ledger, family.availability(_, node.id))
    assert available
      == case list.contains(taken, node.id) {
        True -> family.Claimed
        False -> family.Open
      }
  })
}

pub fn a_family_follows_its_tree_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use #(limits, ops) <- albedo_property.run(60, case_())
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let assert Ok(Nil) = conversation.create(ledger, info("root"))
  let initial = Model(limits, [Node("root", None, "", 0, False)], [], 0)
  let _ =
    list.fold(ops, #(World(ledger, dict.new()), initial), fn(state, op) {
      let #(world, model) = state
      let #(next, want) = step(model, op)
      let #(world, got) = run(world, model, op)
      assert got == want
        as {
          "after "
          <> string.inspect(op)
          <> ": "
          <> string.inspect(got)
          <> " != "
          <> string.inspect(want)
        }
      // Ids follow the model's counter whether or not the op succeeded.
      let next = Model(..next, next: model.next + 1)
      check(world, next)
      #(world, next)
    })
  runtime.stop(host)
}
