//// Moving a session's workspace, locally or to another host
//// (robot-docs/workspaces.md, "Locations"). The destination is checked and
//// canonicalised by `locations.workspace`, then recorded as the family's
//// desired workspace under the configuration validator the client read. A
//// defect stores two spellings of one remote directory, accepts a missing
//// local one, or records a move over a stale validator.

import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_workspace
import albedo/records/transfer/transfer_pair
import albedo/support/store_fixture
import albedo/workspace/locations
import albedo_sdk/location.{Local, Remote}
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/option.{None}

pub fn destinations_are_checked_and_canonical_test() -> Nil {
  assert locations.workspace("box:/srv//app/")
    == Ok(Remote(None, "box", "/srv/app"))
  let assert Error(location.Invalid(_)) = locations.workspace("box:app")
  let assert Error(location.Invalid(_)) =
    locations.workspace("/no/such/albedo/workspace")
  assert locations.workspace("/tmp") == Ok(Local("/tmp"))
}

pub fn a_move_records_the_family_intent_under_its_validator_test() -> Nil {
  let here = transfer_pair.start()
  transfer_pair.session(here, "s", "/tmp", [])
  let version = fn() {
    let assert Ok(current) =
      store.query(here.ledger, session_configuration.read_in(_, "s"))
    session_configuration.Version(current.revision, current.family.revision)
  }
  let before = version()
  let assert Ok(recorded) =
    session_workspace.record(
      here.ledger,
      session_workspace.Request("s", before, "box:/srv/app"),
    )
  assert recorded.previous == "/tmp"
  assert recorded.session_ids == ["s"]
  assert desired(here) == "box:/srv/app"
  // The validator read before the move no longer records one.
  let assert Error(_) =
    session_workspace.record(
      here.ledger,
      session_workspace.Request("s", before, "/tmp"),
    )
  assert desired(here) == "box:/srv/app"
  // And back, under the current validator.
  let assert Ok(back) =
    session_workspace.record(
      here.ledger,
      session_workspace.Request("s", version(), "/tmp"),
    )
  assert back.previous == "box:/srv/app"
  assert desired(here) == "/tmp"
  transfer_pair.stop(here)
}

fn desired(here: transfer_pair.Daemon) -> String {
  let assert Ok([workspace]) =
    store_fixture.read(
      here.ledger,
      "SELECT desired_workspace FROM sessions WHERE id='s'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  workspace
}
