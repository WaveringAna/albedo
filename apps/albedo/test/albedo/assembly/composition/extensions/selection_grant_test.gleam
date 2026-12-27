//// A grant identifies one uninterrupted selection. Once revoked, no
//// later selection may revive the capability held by a queued delivery.

import albedo/generated/sql/assembly/composition/selection_sql
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/selection
import albedo_sdk/storage
import albedo_sdk/store
import gleam/list
import gleam/option.{None, Some}
import qcheck

pub fn revoked_grants_stay_revoked_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use changes <- albedo_property.run(
    16,
    qcheck.fixed_length_list_from(qcheck.bounded_int(0, 2), 15),
  )
  let #(db, scope) = fixture()
  let _ =
    list.fold(changes, #(None, []), fn(state, change) {
      let #(previous, revoked) = state
      let assert Ok(current) =
        storage.writing(scope, fn(conn) {
          let assert Ok(Nil) = case change {
            2 -> selection_sql.record(conn, "session", "honcho")
            value ->
              selection_sql.set_extension_enabled(
                conn,
                "session",
                "honcho",
                value,
              )
          }
          selection.acquire_grant_in(scope, conn, "session")
        })
      case change, current {
        1, Some(grant) -> {
          assert case previous {
            Some(old) -> grant == old
            None -> !list.contains(revoked, grant)
          }
          #(current, revoked)
        }
        0, None | 2, None -> #(
          None,
          list.append(option.values([previous]), revoked),
        )
        _, _ -> panic as "grant disagrees with explicit selection"
      }
    })
  assert store.close(db) == Ok(Nil)
}

fn fixture() -> #(store.Store, storage.Storage) {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY); INSERT INTO sessions VALUES('session');",
      core_store.tables(),
    )
  let scope = storage.new(db, "honcho", [])
  let assert Ok(Nil) =
    storage.writing(scope, extension_sql.create_session_extensions)
  #(db, scope)
}

pub fn effective_grants_follow_the_override_or_default_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use changes <- albedo_property.run(
    24,
    qcheck.fixed_length_list_from(qcheck.bounded_int(0, 4), 16),
  )
  let #(db, scope) = fixture()
  // A send persisted before effective grants existed still has its original token.
  let assert Ok(Some(legacy)) =
    storage.writing(scope, fn(conn) {
      let assert Ok(_) =
        selection_sql.set_extension_enabled(conn, "session", "honcho", 1)
      selection.acquire_grant_in(scope, conn, "session")
    })
  let assert Ok(Some(first)) =
    storage.writing(scope, fn(conn) {
      selection.acquire_effective_grant_in(scope, conn, "session", False)
    })
  assert first == legacy
  let _ =
    list.fold(changes, #(Some(True), False, Some(first), []), fn(state, change) {
      let #(choice, default, last, retired) = state
      let #(choice, default) = case change {
        0 -> #(Some(False), default)
        1 -> #(Some(True), default)
        2 -> #(None, default)
        _ -> #(choice, change == 4)
      }
      let assert Ok(current) =
        storage.writing(scope, fn(conn) {
          let assert Ok(_) = case change {
            0 | 1 ->
              selection_sql.set_extension_enabled(
                conn,
                "session",
                "honcho",
                change,
              )
            2 -> selection_sql.record(conn, "session", "honcho")
            _ ->
              extension_sql.reconcile_default(
                db: conn,
                name: "honcho",
                enabled: change - 3,
              )
          }
          selection.acquire_effective_grant_in(scope, conn, "session", default)
        })
      case option.unwrap(choice, default), current {
        True, Some(token) -> {
          assert case last {
            Some(old) -> old == token
            None -> !list.contains(retired, token)
          }
          #(choice, default, current, retired)
        }
        False, None -> #(
          choice,
          default,
          None,
          list.append(option.values([last]), retired),
        )
        _, _ -> panic as "grant disagrees with effective selection"
      }
    })
  assert store.close(db) == Ok(Nil)
}
