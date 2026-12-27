//// Pairing grants a browser signer access to the daemon, so its decisions are
//// security properties: an invitation admits at most one signer, only with
//// its exact code before its monotonic deadline; a wrong, expired, replaced,
//// or missing invitation never grants; a revoked signer never comes back;
//// pausing removes no grant; a relay move drops the open invitation; a
//// forwarded request is authorized exactly for the signers granted now; and
//// each grant keeps the wall time it was paired at while its last connection
//// only moves forward.
//// Generated histories run against `albedo/http/iroh/pairing` the way the
//// actor calls it, and against a small model that ignores the wall clock,
//// while the wall clock jumps backwards and forwards. The actor itself adds
//// only clocks, the file save, and the companion port, so this is the
//// cheapest tier that sees a wrong decision.

import albedo/http/iroh/pairing
import albedo/platform/refusal
import albedo/records/storage/iroh_grants.{type Grants, Grants}
import albedo_property
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

const signers = [
  "aaaaaaaa00000000000000000000000000000000000000000000000000000000",
  "bbbbbbbb11111111111111111111111111111111111111111111111111111111",
  "cccccccc22222222222222222222222222222222222222222222222222222222",
]

const relays = ["https://one.example/", "https://two.example/"]

type Code {
  Current
  Previous
  Extended
  Truncated
  Literal(String)
}

type Op {
  Issue(name: Option(String))
  Redeem(code: Code, signer: String, offered: String)
  /// Both clocks move forward together by `ms`.
  Advance(ms: Int)
  /// Only the wall clock moves, by `seconds` either way.
  WallJump(seconds: Int)
  Revoke(signer: String)
  Rename(signer: String, name: String)
  Disable
  /// Set the relay from the current tag, or from a stale one.
  Configure(relay: String, stale: Bool)
  Connect(signer: String)
}

fn signer() -> qcheck.Generator(String) {
  pick(signers)
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn op() -> List(#(Int, qcheck.Generator(Op))) {
  let code =
    qcheck.from_weighted_generators(#(6, qcheck.return(Current)), [
      #(2, qcheck.return(Previous)),
      #(1, qcheck.return(Extended)),
      #(1, qcheck.return(Truncated)),
      #(1, qcheck.map(pick(["", "code-1", "nope"]), Literal)),
    ])
  [
    #(3, qcheck.map(qcheck.option_from(pick(["laptop", "Browser"])), Issue)),
    #(9, qcheck.map3(code, signer(), pick(["Browser", "phone"]), Redeem)),
    #(
      3,
      qcheck.map(
        pick([0, 1, 1000, 120_000, 299_999, 300_000, 400_000]),
        Advance,
      ),
    ),
    #(2, qcheck.map(pick([-100_000, -400, -1, 1, 400, 100_000]), WallJump)),
    #(2, qcheck.map(signer(), Revoke)),
    #(1, qcheck.map2(signer(), pick(["work", "phone"]), Rename)),
    #(1, qcheck.return(Disable)),
    #(2, qcheck.map2(pick(relays), qcheck.bool(), Configure)),
    #(2, qcheck.map(signer(), Connect)),
  ]
}

// ---- The model ----

type Invitation {
  Invitation(
    code: String,
    expires_ms: Int,
    used_by: Option(String),
    name: Option(String),
  )
}

/// When a granted signer was paired and last connected, in wall-clock
/// seconds.
type Times {
  Times(paired_at: Int, last_connected_at: Int)
}

type Model {
  Model(
    enabled: Bool,
    granted: Dict(String, String),
    times: Dict(String, Times),
    revoked: List(String),
    invitation: Option(Invitation),
    relay: Option(String),
  )
}

type Outcome {
  Done
  Refused(code: String)
}

type World {
  World(
    state: pairing.State,
    model: Model,
    monotonic: Int,
    wall: Int,
    issued: Int,
  )
}

fn code_for(issued: Int) -> String {
  "code-" <> string.inspect(issued) <> "-0123456789abcdef"
}

fn chosen(code: Code, issued: Int) -> String {
  case code {
    Current -> code_for(issued)
    Previous -> code_for(issued - 1)
    Extended -> code_for(issued) <> "x"
    Truncated -> string.drop_end(code_for(issued), 1)
    Literal(text) -> text
  }
}

fn model_step(world: World, op: Op) -> #(Model, Outcome) {
  let model = world.model
  case op {
    Issue(name) -> #(
      Model(
        ..model,
        enabled: True,
        invitation: Some(Invitation(
          code_for(world.issued + 1),
          world.monotonic + 300_000,
          None,
          name,
        )),
      ),
      Done,
    )
    Redeem(code, signer, offered) -> redeem_model(world, code, signer, offered)
    Revoke(signer) -> revoke_model(model, signer)
    Rename(signer, name) -> rename_model(model, signer, name)
    Disable -> disable_model(model)
    Configure(relay, stale) -> configure_model(model, relay, stale)
    Connect(signer) -> connect_model(world, signer)
    Advance(_) | WallJump(_) -> #(model, Done)
  }
}

fn revoke_model(model: Model, signer: String) -> #(Model, Outcome) {
  case dict.has_key(model.granted, signer) {
    True -> #(
      Model(
        ..model,
        granted: dict.delete(model.granted, signer),
        times: dict.delete(model.times, signer),
        revoked: [signer, ..model.revoked],
      ),
      Done,
    )
    False -> #(model, Done)
  }
}

fn rename_model(
  model: Model,
  signer: String,
  name: String,
) -> #(Model, Outcome) {
  case dict.has_key(model.granted, signer) {
    True -> #(
      Model(..model, granted: dict.insert(model.granted, signer, name)),
      Done,
    )
    False -> #(model, Done)
  }
}

fn disable_model(model: Model) -> #(Model, Outcome) {
  case model.enabled {
    True -> #(Model(..model, enabled: False, invitation: None), Done)
    False -> #(model, Done)
  }
}

fn configure_model(
  model: Model,
  relay: String,
  stale: Bool,
) -> #(Model, Outcome) {
  case stale {
    True -> #(model, Refused("precondition_failed"))
    False -> {
      let effective = option.unwrap(model.relay, pairing.default_relay)
      case relay == effective, model.enabled {
        True, _ -> #(model, Done)
        False, True -> #(
          Model(..model, relay: Some(relay), invitation: None),
          Done,
        )
        False, False -> #(Model(..model, relay: Some(relay)), Done)
      }
    }
  }
}

fn connect_model(world: World, signer: String) -> #(Model, Outcome) {
  let model = world.model
  case dict.has_key(model.granted, signer) {
    True -> #(
      Model(..model, times: connected(model.times, signer, world.wall)),
      Done,
    )
    False -> #(model, Done)
  }
}

/// A signer that connects at wall time `now`: a new grant is paired then,
/// and an existing one's last connection moves to `now` unless it is later.
fn connected(
  times: Dict(String, Times),
  signer: String,
  now: Int,
) -> Dict(String, Times) {
  case dict.get(times, signer) {
    Ok(Times(paired_at:, last_connected_at:)) ->
      dict.insert(
        times,
        signer,
        Times(paired_at, case now > last_connected_at {
          True -> now
          False -> last_connected_at
        }),
      )
    Error(_) -> dict.insert(times, signer, Times(now, now))
  }
}

/// The label a newly paired signer gets: the name chosen with the
/// invitation, else the offered name, with the generic name made distinct.
fn label(chosen: Option(String), offered: String, signer: String) -> String {
  case chosen, offered {
    Some(name), _ -> name
    None, "Browser" -> "Browser " <> string.slice(signer, 0, 8)
    None, name -> name
  }
}

// ---- The pairing decisions, called as the actor calls them ----

fn system_step(world: World, op: Op) -> #(pairing.State, Outcome) {
  let state = world.state
  let grants = state.grants
  case op {
    Issue(name) -> {
      let grants = option.unwrap(pairing.enable(grants, "", None), grants)
      let pending =
        pairing.pending(code_for(world.issued + 1), name, world.monotonic)
      #(pairing.State(grants, Some(pending)), Done)
    }
    Redeem(code, signer, offered) -> redeem_system(world, code, signer, offered)
    Revoke(signer) -> #(saved(state, pairing.revoke(grants, signer)), Done)
    Rename(signer, name) -> rename_system(state, signer, name)
    Disable -> #(option.unwrap(pairing.disable(state), state), Done)
    Configure(relay, stale) -> configure_system(state, relay, stale)
    Connect(signer) -> #(
      saved(state, pairing.record_connection(grants, signer, world.wall)),
      Done,
    )
    Advance(_) | WallJump(_) -> #(state, Done)
  }
}

fn redeem_system(
  world: World,
  code: Code,
  signer: String,
  offered: String,
) -> #(pairing.State, Outcome) {
  let state = world.state
  case
    pairing.redeem(
      state,
      chosen(code, world.issued),
      signer,
      offered,
      world.monotonic,
      world.wall,
    )
  {
    Ok(pairing.Granted(next)) -> #(next, Done)
    Ok(pairing.AlreadyGranted) -> #(state, Done)
    Error(reason) -> #(state, refused(reason))
  }
}

fn rename_system(
  state: pairing.State,
  signer: String,
  name: String,
) -> #(pairing.State, Outcome) {
  case pairing.rename(state.grants, signer, name) {
    Ok(next) -> #(saved(state, next), Done)
    Error(Nil) -> #(state, Done)
  }
}

fn configure_system(
  state: pairing.State,
  relay: String,
  stale: Bool,
) -> #(pairing.State, Outcome) {
  let current = pairing.addresses_tag(pairing.addresses(state.grants, ""))
  let observed = case stale {
    True -> current <> "stale"
    False -> current
  }
  case
    pairing.configure(state, "", observed, pairing.Keep, pairing.Set(relay))
  {
    Ok(reconfiguration) ->
      case reconfiguration.save {
        True -> #(reconfiguration.state, Done)
        False -> #(state, Done)
      }
    Error(reason) -> #(state, refused(reason))
  }
}

fn saved(state: pairing.State, next: Option(Grants)) -> pairing.State {
  case next {
    Some(grants) -> pairing.State(..state, grants:)
    None -> state
  }
}

fn refused(reason: refusal.Refusal) -> Outcome {
  Refused(refusal.failure(reason).code)
}

fn advance(world: World, op: Op) -> World {
  case op {
    Issue(_) -> World(..world, issued: world.issued + 1)
    Advance(ms) ->
      World(
        ..world,
        monotonic: world.monotonic + ms,
        wall: world.wall + ms / 1000,
      )
    WallJump(seconds) -> World(..world, wall: world.wall + seconds)
    _ -> world
  }
}

fn check(world: World, before: Grants, op: Op) -> Nil {
  let grants = world.state.grants
  let model = world.model
  check_browser_grants(grants, model, op)
  assert grants.enabled == model.enabled
  let redeemed_by = option.map(world.state.invitation, fn(p) { p.redeemed_by })
  let used_by = option.map(model.invitation, fn(i) { i.used_by })
  assert redeemed_by == used_by as string.inspect(op)
  // A record is never moved back, and the pairing time never changes.
  dict.each(grants.browsers, fn(id, browser) {
    case dict.get(before.browsers, id) {
      Ok(old) -> {
        assert browser.paired_at == old.paired_at
        assert browser.last_connected_at >= old.last_connected_at
      }
      Error(_) -> Nil
    }
  })
  let times =
    dict.map_values(grants.browsers, fn(_, browser) {
      Times(browser.paired_at, browser.last_connected_at)
    })
  assert times == model.times as string.inspect(op)
}

fn replay(ops: List(Op), wall: Int) -> Nil {
  let world =
    World(
      state: pairing.State(
        Grants(False, dict.new(), [], None, None, None, False),
        None,
      ),
      model: Model(False, dict.new(), dict.new(), [], None, None),
      // The VM's monotonic clock is often negative.
      monotonic: -576_460_000_000,
      wall:,
      issued: 0,
    )
  let _ =
    list.fold(ops, world, fn(world, op) {
      let before = world.state.grants
      let #(model, want) = model_step(world, op)
      let #(state, got) = system_step(world, op)
      assert got == want as string.inspect(op)
      let world = advance(World(..world, state:, model:), op)
      check(world, before, op)
      world
    })
  Nil
}

pub fn pairing_decisions_match_the_model_test_() -> albedo_property.Timed {
  albedo_property.within(60, fn() {
    albedo_property.run(
      400,
      qcheck.tuple2(
        albedo_property.sequence(op(), 1, 40),
        pick([1_700_000_000, 0, 4_000_000_000]),
      ),
      fn(input) { replay(input.0, input.1) },
    )
  })
}

/// A paired signer that connects after the clock moved on records that
/// connection, and an earlier wall time does not move it back.
pub fn a_later_connection_is_recorded_test() -> Nil {
  replay(
    [
      Issue(None),
      Redeem(Current, x, "Browser"),
      Advance(120_000),
      Connect(x),
      WallJump(-400),
      Connect(x),
    ],
    1_700_000_000,
  )
}

// ---- Named cases the maintainer decided ----

const x = "aaaaaaaa00000000000000000000000000000000000000000000000000000000"

const y = "bbbbbbbb11111111111111111111111111111111111111111111111111111111"

fn issued() -> pairing.State {
  pairing.State(
    Grants(True, dict.new(), [], None, None, None, False),
    Some(pairing.pending("live", None, 0)),
  )
}

/// A second app presenting the live code of a used invitation learns that it
/// was used; with a wrong code it learns nothing more than with any other.
pub fn a_used_invitation_is_told_apart_only_with_its_code_test() -> Nil {
  let assert Ok(pairing.Granted(state)) =
    pairing.redeem(issued(), "live", x, "Browser", 1, 10)
  assert pairing.redeem(state, "live", y, "Browser", 2, 10)
    == Error(refusal.IrohInvitationUsed)
  assert pairing.redeem(state, "dead", y, "Browser", 2, 10)
    == Error(refusal.IrohInvitationForbidden)
  let used = refusal.failure(refusal.IrohInvitationUsed)
  assert #(used.status, used.code) == #(403, "iroh_invitation_used")
}

fn redeem_model(
  world: World,
  code: Code,
  signer: String,
  offered: String,
) -> #(Model, Outcome) {
  let model = world.model

  let code = chosen(code, world.issued)
  case model.invitation {
    Some(invitation)
      if invitation.code == code && world.monotonic < invitation.expires_ms
    ->
      case list.contains(model.revoked, signer), invitation.used_by {
        True, _ -> #(model, Refused("iroh_invitation_forbidden"))
        False, Some(peer) if peer == signer -> #(model, Done)
        False, Some(_) -> #(model, Refused("iroh_invitation_used"))
        False, None -> {
          let name = case dict.get(model.granted, signer) {
            Ok(name) -> name
            Error(_) -> label(invitation.name, offered, signer)
          }
          #(
            Model(
              ..model,
              granted: dict.insert(model.granted, signer, name),
              times: connected(model.times, signer, world.wall),
              invitation: Some(Invitation(..invitation, used_by: Some(signer))),
            ),
            Done,
          )
        }
      }
    _ -> #(model, Refused("iroh_invitation_forbidden"))
  }
}

fn check_browser_grants(grants: Grants, model: Model, op: Op) -> Nil {
  let names =
    dict.to_list(grants.browsers)
    |> list.map(fn(pair) { #(pair.0, { pair.1 }.name) })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let expected =
    dict.to_list(model.granted)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  assert names == expected as string.inspect(op)
  list.each(signers, fn(signer) {
    let allowed = case pairing.authorized(grants, signer) {
      Ok(browser) -> browser.id == signer
      Error(reason) -> {
        assert reason == refusal.IrohBrowserForbidden
        False
      }
    }
    assert allowed == dict.has_key(model.granted, signer) as signer
    assert list.contains(grants.revoked, signer)
      == list.contains(model.revoked, signer)
  })
}
