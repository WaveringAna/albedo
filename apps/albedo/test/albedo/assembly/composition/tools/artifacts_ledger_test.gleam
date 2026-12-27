//// A save uploads its files first and names them in a version afterwards.
//// Deleting another artifact in between must leave those files for the save.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/ledger
import albedo_sdk/storage
import gleam/option.{None, Some}

fn start() -> ledger.Store {
  let assert Ok(opened) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.new(opened, "artifacts", ledger.tables)
  let assert Ok(_) = storage.query(scope, ledger_sql.initialise_schema)
  scope
}

fn create(
  scope: ledger.Store,
  bytes: BitArray,
) -> Result(String, ledger.Error) {
  let hash = ledger.hash(bytes)
  let file = ledger.File("index.html", hash, 5)
  let save =
    ledger.Save(None, Some("page"), None, Some([file]), "s", "/w", None)
  case ledger.save(scope, save) {
    Ok(#(artifact, _)) -> Ok(artifact.id)
    Error(error) -> Error(error)
  }
}

pub fn deleting_an_artifact_keeps_files_uploaded_for_another_save_test() -> Nil {
  let scope = start()
  let assert Ok(_) = ledger.put(scope, ledger.hash(<<"other">>), <<"other">>)
  let assert Ok(other) = create(scope, <<"other">>)
  let assert Ok(_) = ledger.put(scope, ledger.hash(<<"fresh">>), <<"fresh">>)
  let assert Ok(_) = ledger.delete(scope, other)
  let assert Ok(_) = create(scope, <<"fresh">>)
  Nil
}

pub fn deleting_an_artifact_keeps_files_a_save_found_already_stored_test() -> Nil {
  let scope = start()
  let assert Ok(_) = ledger.put(scope, ledger.hash(<<"share">>), <<"share">>)
  let assert Ok(first) = create(scope, <<"share">>)
  // The second save finds the bytes stored, so it does not upload them.
  let assert Ok([]) = ledger.missing(scope, [ledger.hash(<<"share">>)])
  let assert Ok(_) = ledger.delete(scope, first)
  let assert Ok(_) = create(scope, <<"share">>)
  Nil
}
