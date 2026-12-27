//// Changing the pairing addresses must not lose a concurrent edit, change a
//// field the caller did not name, or leave the companion on an old relay:
//// a change from a stale tag changes nothing; one from the current tag sets
//// exactly the named fields, and `Reset` restores the default; the
//// companion restarts, dropping the open invitation, exactly when pairing is
//// on and the relay in effect moves; and the tag changes whenever an address
//// in effect does. Equivalent spellings of one relay, saved, set, or from
//// `ALBEDO_IROH_RELAY`, are one relay: the same tag, no restart, and the
//// open invitation kept. The tag also covers where a reset relay goes, so
//// a change read under another `ALBEDO_IROH_RELAY` is refused.
//// `pairing.configure` is pure, so this is checked there.
////
//// The relay in effect is the saved one, else `ALBEDO_IROH_RELAY`, else the
//// saved automatic choice, else the built-in relay. Only a reset that
//// measured again (`Remeasured`) changes the automatic choice, to the
//// measured candidate, or to the built-in relay when measuring failed or
//// answered something that is not a candidate. Turning pairing on measures
//// only with nothing saved or set and no app paired, and saves the choice
//// then, so it never changes afterwards on its own.

import albedo/http/iroh/pairing.{type Change, Keep, Remeasured, Reset, Set}
import albedo/platform/refusal
import albedo/records/storage/iroh_grants.{Grants}
import albedo_property
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

type Observed {
  Current
  /// The tag of the addresses as they would be with these saved values.
  Older(web_url: Option(String), relay: Option(String), automatic: Bool)
  /// The tag of the same saved addresses read under another
  /// `ALBEDO_IROH_RELAY`, as before a restart that changed it.
  Restarted(environment: String)
  Text(String)
}

type Case {
  Case(
    enabled: Bool,
    web_url: Option(String),
    relay: Option(String),
    automatic: Option(String),
    environment: String,
    open: Bool,
    observed: Observed,
    web_change: Change,
    relay_change: Change,
  )
}

fn pick(first: a, rest: List(a)) -> qcheck.Generator(a) {
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn web() -> qcheck.Generator(String) {
  pick(pairing.default_web_url, ["https://web.example", "http://localhost:8080"])
}

fn relay() -> qcheck.Generator(String) {
  pick(pairing.default_relay, [
    "https://r.example/", "https://r.example", "https://R.Example:443/",
    "https://env.example/", "https://ENV.example:443", "https://127.0.0.1./",
    "https://127.0.0.1",
  ])
}

/// The one spelling of each relay the generators use, as the companion
/// reports it. An unusable environment value stays as written.
fn spelled(relay: String) -> String {
  case relay {
    "https://r.example/" | "https://r.example" | "https://R.Example:443/" ->
      "https://r.example/"
    "https://env.example"
    | "https://env.example/"
    | "https://ENV.example:443" -> "https://env.example/"
    "https://127.0.0.1./" | "https://127.0.0.1" -> "https://127.0.0.1/"
    "not a relay" -> "not a relay"
    relay if relay == pairing.default_relay -> relay
    _ -> panic as { "unexpected relay " <> relay }
  }
}

fn change(value: qcheck.Generator(String)) -> qcheck.Generator(Change) {
  qcheck.from_weighted_generators(#(2, qcheck.return(Keep)), [
    #(1, qcheck.return(Reset)),
    #(3, qcheck.map(value, Set)),
  ])
}

/// What measuring answered: a candidate, nothing, or a relay that is not a
/// candidate.
fn measured() -> qcheck.Generator(Option(String)) {
  qcheck.option_from(
    pick("https://euc1-1.relay.n0.iroh.link/", [
      pairing.default_relay, "https://aps1-1.relay.n0.iroh.link/",
      "https://r.example/",
    ]),
  )
}

fn relay_change() -> qcheck.Generator(Change) {
  qcheck.from_weighted_generators(#(5, change(relay())), [
    #(2, qcheck.map(measured(), Remeasured)),
  ])
}

/// A saved automatic choice: none, or a candidate.
fn automatic() -> qcheck.Generator(Option(String)) {
  qcheck.option_from(
    pick(pairing.default_relay, ["https://euc1-1.relay.n0.iroh.link/"]),
  )
}

fn observed() -> qcheck.Generator(Observed) {
  qcheck.from_weighted_generators(#(4, qcheck.return(Current)), [
    #(
      2,
      qcheck.map3(
        qcheck.option_from(web()),
        qcheck.option_from(relay()),
        qcheck.bool(),
        Older,
      ),
    ),
    #(1, qcheck.map(pick("", ["*", "\"x\""]), Text)),
    #(1, qcheck.map(environment(), Restarted)),
  ])
}

fn environment() -> qcheck.Generator(String) {
  pick("", [
    "https://env.example", "https://env.example/", "https://ENV.example:443",
    "https://127.0.0.1./", "not a relay",
  ])
}

fn case_() -> qcheck.Generator(Case) {
  use #(enabled, web_url, relay_saved, automatic, environment) <- qcheck.bind(
    qcheck.tuple5(
      qcheck.bool(),
      qcheck.option_from(web()),
      qcheck.option_from(relay()),
      automatic(),
      environment(),
    ),
  )
  use #(open, observed, web_change, relay_change) <- qcheck.map(qcheck.tuple4(
    qcheck.bool(),
    observed(),
    change(web()),
    relay_change(),
  ))
  Case(
    enabled:,
    web_url:,
    relay: relay_saved,
    automatic:,
    environment:,
    open:,
    observed:,
    web_change:,
    relay_change:,
  )
}

/// What each address is in effect, worked out from the documented order: a
/// saved value, then (for the relay) `ALBEDO_IROH_RELAY`, then the automatic
/// choice, then the default. A relay is read in its one spelling.
fn effective(
  web_url: Option(String),
  relay: Option(String),
  automatic: Option(String),
  environment: String,
) -> pairing.Addresses {
  let #(in_effect, source) = case relay, environment, automatic {
    Some(saved), _, _ -> #(spelled(saved), pairing.SavedRelay)
    None, "", Some(chosen) -> #(chosen, pairing.AutomaticRelay)
    None, "", None -> #(pairing.default_relay, pairing.UnchosenRelay)
    None, set, _ -> #(spelled(set), pairing.EnvironmentRelay)
  }
  pairing.Addresses(
    option.unwrap(web_url, pairing.default_web_url),
    in_effect,
    source,
    case environment {
      "" -> None
      set -> Some(spelled(set))
    },
  )
}

fn applied(change: Change, saved: Option(String)) -> Option(String) {
  case change {
    Keep -> saved
    Reset | Remeasured(_) -> None
    Set(value) -> Some(value)
  }
}

/// The automatic choice after `change`: only a new measurement changes it,
/// and only a candidate is ever saved.
fn chosen(change: Change, saved: Option(String)) -> Option(String) {
  case change {
    Remeasured(Some("https://euc1-1.relay.n0.iroh.link/")) ->
      Some("https://euc1-1.relay.n0.iroh.link/")
    Remeasured(Some("https://aps1-1.relay.n0.iroh.link/")) ->
      Some("https://aps1-1.relay.n0.iroh.link/")
    Remeasured(_) -> Some(pairing.default_relay)
    Keep | Reset | Set(_) -> saved
  }
}

pub fn address_changes_follow_the_tag_and_name_their_fields_test() -> Nil {
  albedo_property.run(1500, case_(), fn(c) {
    let grants =
      Grants(
        c.enabled,
        dict.from_list([
          #("id", iroh_grants.Browser("id", "phone", 1, 2)),
        ]),
        ["gone"],
        c.web_url,
        c.relay,
        c.automatic,
        False,
      )
    let invitation = pairing.pending("code", None, 0)
    let state =
      pairing.State(grants, case c.open {
        True -> Some(invitation)
        False -> None
      })
    let before = effective(c.web_url, c.relay, c.automatic, c.environment)
    assert pairing.addresses(grants, c.environment) == before
      as string.inspect(c)
    let current = pairing.addresses_tag(before)
    let tag = observed_tag(c, current)
    // A client that read another reset target holds another tag, so it
    // cannot reset onto a relay it never saw.
    case c.observed {
      Restarted(environment) -> {
        let reviewed = effective(c.web_url, c.relay, c.automatic, environment)
        assert { tag == current } == { reviewed == before } as string.inspect(c)
      }
      _ -> Nil
    }
    let outcome =
      pairing.configure(state, c.environment, tag, c.web_change, c.relay_change)
    case tag == current {
      False -> {
        assert outcome == Error(refusal.IrohAddressesChanged)
          as string.inspect(c)
      }
      True -> {
        let assert Ok(r) = outcome as string.inspect(c)
        check_reconfiguration(c, state, r, before, current)
      }
    }
  })
}

fn is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}

// ---- Turning pairing on ----

type Start {
  Start(
    enabled: Bool,
    relay: Option(String),
    automatic: Option(String),
    environment: String,
    paired: Bool,
    measured: Option(String),
  )
}

fn start() -> qcheck.Generator(Start) {
  use #(enabled, relay_saved, automatic, environment) <- qcheck.bind(
    qcheck.tuple4(
      qcheck.bool(),
      qcheck.option_from(relay()),
      automatic(),
      environment(),
    ),
  )
  use #(paired, measured) <- qcheck.map(qcheck.tuple2(qcheck.bool(), measured()))
  Start(enabled, relay_saved, automatic, environment, paired, measured)
}

/// Turning pairing on measures only when the automatic relay is about to come
/// into effect for the first time with no app paired, and then saves the
/// measured candidate, or the built-in relay when there is none. When an app
/// is paired, the choice saved is the relay that app reaches now. Nothing
/// else about the grants changes, and an existing choice is never replaced.
pub fn turning_pairing_on_measures_once_and_saves_the_choice_test() -> Nil {
  albedo_property.run(1500, start(), fn(c) {
    let browsers = case c.paired {
      True ->
        dict.from_list([#("id", iroh_grants.Browser("id", "phone", 1, 2))])
      False -> dict.new()
    }
    let grants =
      Grants(c.enabled, browsers, [], None, c.relay, c.automatic, False)
    let measures =
      !c.enabled
      && c.relay == None
      && c.environment == ""
      && c.automatic == None
      && !c.paired
    assert pairing.measures(grants, c.environment) == measures
      as string.inspect(c)
    let before = pairing.addresses(grants, c.environment)
    case pairing.enable(grants, c.environment, c.measured) {
      None -> {
        assert c.enabled as string.inspect(c)
      }
      Some(next) -> {
        assert !c.enabled as string.inspect(c)
        let expected = case c.automatic, c.relay, c.environment, measures {
          Some(_), _, _, _ | None, Some(_), _, _ -> c.automatic
          None, None, "", True -> chosen(Remeasured(c.measured), None)
          None, None, "", False -> Some(pairing.default_relay)
          None, None, _, _ -> None
        }
        assert next
          == Grants(..grants, enabled: True, automatic_relay: expected)
          as string.inspect(c)
        let after = pairing.addresses(next, c.environment)
        // Without a measurement, the relay in effect stays where it was.
        assert measures || after.relay == before.relay as string.inspect(c)
        // A second enable, once pairing is off again, never measures.
        assert !pairing.measures(Grants(..next, enabled: False), c.environment)
          || expected == None
          as string.inspect(c)
      }
    }
  })
}

/// A home whose grants file was written before the automatic choice keeps the
/// relay its paired apps use, without measuring, whether pairing is on or off.
pub fn a_home_from_before_the_automatic_choice_keeps_its_relay_test() -> Nil {
  let assert Ok(earlier) =
    iroh_grants.decode(
      "{\"version\":1,\"enabled\":true,\"browsers\":[{\"id\":\"a\",\"name\":\"phone\",\"paired_at\":1,\"last_connected_at\":2}],\"revoked\":[]}",
    )
  let off = Grants(..earlier, enabled: False, browsers: dict.new())
  list.each([earlier, off], fn(grants) {
    let addresses = pairing.addresses(grants, "")
    assert addresses.relay == "https://use1-1.relay.n0.iroh.link/"
    assert addresses.source == pairing.AutomaticRelay
    assert !pairing.measures(grants, "")
  })
  let assert Some(on) =
    pairing.enable(off, "", Some("https://euc1-1.relay.n0.iroh.link/"))
  assert pairing.addresses(on, "").relay == "https://use1-1.relay.n0.iroh.link/"
}

fn observed_tag(c: Case, current: String) -> String {
  case c.observed {
    Current -> current
    Older(web_url, relay, automatic) ->
      pairing.addresses_tag(effective(
        web_url,
        relay,
        case automatic {
          True -> Some(pairing.default_relay)
          False -> None
        },
        c.environment,
      ))
    Restarted(environment) ->
      pairing.addresses_tag(effective(
        c.web_url,
        c.relay,
        c.automatic,
        environment,
      ))
    Text(text) -> text
  }
}

fn check_reconfiguration(
  c: Case,
  state: pairing.State,
  r: pairing.Reconfiguration,
  before: pairing.Addresses,
  current: String,
) -> Nil {
  let grants = state.grants
  let next =
    Grants(
      ..grants,
      web_url: applied(c.web_change, c.web_url),
      relay: applied(c.relay_change, c.relay),
      automatic_relay: chosen(c.relay_change, c.automatic),
    )
  let after =
    effective(next.web_url, next.relay, next.automatic_relay, c.environment)
  let restart = c.enabled && after.relay != before.relay
  assert r.state.grants == next as string.inspect(c)
  assert r.addresses == after as string.inspect(c)
  assert r.save == { next != grants } as string.inspect(c)
  assert r.restart == restart as string.inspect(c)
  assert r.state.invitation
    == case restart {
      True -> None
      False -> state.invitation
    }
    as string.inspect(c)
  assert { pairing.addresses_tag(after) != current } == { after != before }
    as string.inspect(c)
  // The tag the reply carries is accepted by the next change.
  assert pairing.configure(
      r.state,
      c.environment,
      pairing.addresses_tag(r.addresses),
      Keep,
      Keep,
    )
    |> is_ok
}
