//// Deleting a session removes every row any table keeps for it, and no row
//// of another session.
////
//// `conversation.delete_claimed` clears a list of core tables it names
//// itself, then runs each installed extension's cleaner, so a table core or
//// an extension adds is forgotten until someone remembers to clear it. This
//// reads the schema the runtime builds with every installed extension, puts
//// a row for each of two sessions into every table with a `session` column
//// that takes one, deletes one session, and checks that exactly its rows
//// went. A new table is covered without anyone listing it here.

import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/sessions/family as daemon_family
import albedo/runtime
import albedo/session/registry
import albedo_clock
import albedo_model as types
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import sqlight

/// Rows that outlive their session by design: paperclip provenance, the
/// retained outcomes of identified inputs, artifacts (which outlive the
/// session that made them), and kernels still to be reaped.
/// `photon_pairing` is one row mirroring `photon.json`, which the Photon
/// manager republishes from that file. `moves` keeps a running move's row for
/// its driver; the test below checks that ended moves go.
const kept = [
  "paperclips",
  "input_turns",
  "artifacts",
  "kernel_orphans",
  "photon_pairing",
  "moves",
]

pub fn deleting_a_session_clears_every_session_keyed_table_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  create(ledger, "doomed")
  create(ledger, "survivor")
  let assert Ok(tables) = store.query(ledger, keyed_tables)
  // The default extensions' session tables are part of the schema read.
  assert list.length(tables) > 20
  // Claimed first: the claim reads the family rows seeded below.
  let assert Ok(captured) = conversation.capture(ledger, "doomed")
  let assert Ok(claim) =
    daemon_family.claim_deletion(
      ledger,
      daemon_family.DeletionRequest(
        "doomed",
        captured.configuration.revision,
        captured.family.revision,
        False,
      ),
      "delete-doomed",
      albedo_clock.monotonic_ms() + 5000,
    )
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      use _ <- result.try(albedo_sqlite.exec("PRAGMA foreign_keys=OFF", on: db))
      let seeded =
        list.try_each(tables, fn(table) {
          use _ <- result.try(seed(db, table, "doomed", 1))
          seed(db, table, "survivor", 2)
        })
      use _ <- result.try(seeded)
      // A seeded row whose key names no parent row goes again, so the
      // store the deletion sees holds only rows it could hold.
      use _ <- result.try(drop_orphans(db))
      albedo_sqlite.exec("PRAGMA foreign_keys=ON", on: db)
    })
  // A trigger or a singleton key leaves a few tables without a row; the
  // rest must hold one, or the check below would see nothing.
  let seeded =
    counts(ledger, tables, "doomed") |> list.filter(fn(c) { !empty(c) })
  assert list.length(seeded) > 20
  let survivor = counts(ledger, tables, "survivor")
  let assert Ok(_) =
    conversation.delete_claimed(ledger, "doomed", claim, runtime.cleaners(host))
  // Every table lost the deleted session's rows and kept the other's.
  assert counts(ledger, tables, "doomed") |> list.filter(fn(c) { !empty(c) })
    == []
  assert counts(ledger, tables, "survivor") == survivor
  runtime.stop(host)
}

pub fn deleting_a_session_drops_its_ended_moves_only_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  create(ledger, "doomed")
  create(ledger, "survivor")
  let moves = [
    #("ended", "doomed", "active"),
    #("refused", "doomed", "failed"),
    #("running", "doomed", "copying"),
    #("other", "survivor", "active"),
  ]
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      list.try_each(moves, fn(move) {
        let #(id, session, state) = move
        use _ <- result.try(
          albedo_sqlite.run(
            "INSERT INTO moves(id,session,target,state,created_at,updated_at)
             VALUES(?,?,'host',?,0,0)",
            on: db,
            with: [sqlight.text(id), sqlight.text(session), sqlight.text(state)],
          ),
        )
        albedo_sqlite.run(
          "INSERT INTO move_occurrences(move,kind,origin,key)
             VALUES(?,'schedule','here','key')",
          on: db,
          with: [sqlight.text(id)],
        )
      })
    })
  let assert Ok(captured) = conversation.capture(ledger, "doomed")
  let assert Ok(claim) =
    daemon_family.claim_deletion(
      ledger,
      daemon_family.DeletionRequest(
        "doomed",
        captured.configuration.revision,
        captured.family.revision,
        False,
      ),
      "delete-doomed",
      albedo_clock.monotonic_ms() + 5000,
    )
  let assert Ok(_) =
    conversation.delete_claimed(ledger, "doomed", claim, runtime.cleaners(host))
  let ids = fn(sql) {
    let assert Ok(ids) =
      store.query(ledger, fn(db) {
        albedo_sqlite.rows(
          sql,
          on: db,
          with: [],
          expecting: decode.field(0, decode.string, decode.success),
        )
      })
    ids
  }
  assert ids("SELECT id FROM moves ORDER BY id") == ["other", "running"]
  assert ids("SELECT move FROM move_occurrences ORDER BY move")
    == ["other", "running"]
  runtime.stop(host)
}

pub fn cleaners_do_not_redundantly_delete_cascade_reachable_tables_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  create(ledger, "doomed")
  create(ledger, "survivor")
  let assert Ok(cascade_tables) = store.query(ledger, cascade_reachable_tables)
  assert list.length(cascade_tables) > 10
  let assert Ok(Nil) = seed_cascade_fixture(ledger, cascade_tables)
  // Seed a surviving work item whose parent belongs to the deleted session,
  // confirming work's parent-column update does not false-positive.
  let assert Ok(survivor_work_id) = seed_work_parent_child(ledger)
  let before = total_counts(ledger, cascade_tables)
  assert list.length(list.filter(before, fn(count) { count.1 >= 2 })) > 10
  // Run cleaners before deleting the session row to observe their effects
  // independently of ON DELETE CASCADE.
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      list.try_each(runtime.cleaners(host), fn(clean) { clean(db, "doomed") })
    })
  let after_cleaners = total_counts(ledger, cascade_tables)
  assert deleted_tables(before, after_cleaners) == []
  assert work_state_after_clean(ledger, survivor_work_id) == #(0, 1, None)
  // Confirm ON DELETE CASCADE removes the doomed session's seeded rows once
  // the session row itself is deleted, while keeping the survivor's rows.
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.run("DELETE FROM sessions WHERE id=?", on: db, with: [
        sqlight.text("doomed"),
      ])
    })
  let after_cascade = total_counts(ledger, cascade_tables)
  let unchanged_seeded =
    list.zip(before, after_cascade)
    |> list.filter(fn(pair) {
      let #(#(_, count_before), #(_, count_after)) = pair
      count_before == 2 && count_after != 1
    })
  assert unchanged_seeded == []
  runtime.stop(host)
}

pub fn redundant_cascade_cleanup_detection_catches_direct_and_transitive_fks_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  create(ledger, "doomed")
  create(ledger, "survivor")
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      use _ <- result.try(albedo_sqlite.exec(
        "CREATE TABLE cascade_parent_probe (
           id INTEGER PRIMARY KEY,
           session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE
         );
         CREATE TABLE cascade_child_probe (
           id INTEGER PRIMARY KEY,
           parent_id INTEGER NOT NULL REFERENCES cascade_parent_probe(id) ON DELETE CASCADE
         );",
        on: db,
      ))
      Ok(Nil)
    })
  let assert Ok(cascade_tables) = store.query(ledger, cascade_reachable_tables)
  assert list.contains(cascade_tables, "cascade_parent_probe")
  assert list.contains(cascade_tables, "cascade_child_probe")
  let probe_tables = ["cascade_parent_probe", "cascade_child_probe"]
  let assert Ok(Nil) = seed_cascade_fixture(ledger, probe_tables)
  let before = total_counts(ledger, probe_tables)
  assert before == [#("cascade_parent_probe", 2), #("cascade_child_probe", 2)]
  let redundant_child_cleaner = fn(db: sqlight.Connection, session: String) {
    albedo_sqlite.run(
      "DELETE FROM cascade_child_probe
       WHERE parent_id IN (SELECT id FROM cascade_parent_probe WHERE session=?)",
      on: db,
      with: [sqlight.text(session)],
    )
  }
  let assert Ok(Nil) = store.query(ledger, redundant_child_cleaner(_, "doomed"))
  let after_child_clean = total_counts(ledger, probe_tables)
  assert deleted_tables(before, after_child_clean) == ["cascade_child_probe"]
  let redundant_parent_cleaner = fn(db: sqlight.Connection, session: String) {
    albedo_sqlite.run(
      "DELETE FROM cascade_parent_probe WHERE session=?",
      on: db,
      with: [sqlight.text(session)],
    )
  }
  let assert Ok(Nil) =
    store.query(ledger, redundant_parent_cleaner(_, "doomed"))
  let after_parent_clean = total_counts(ledger, probe_tables)
  assert deleted_tables(after_child_clean, after_parent_clean)
    == ["cascade_parent_probe"]
  runtime.stop(host)
}

fn empty(count: #(String, Int)) -> Bool {
  count.1 == 0
}

fn create(ledger: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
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
      ),
    )
  Nil
}

/// Every table with a `session` column, except those kept on purpose.
fn keyed_tables(db: sqlight.Connection) -> Result(List(String), String) {
  use tables <- result.try(albedo_sqlite.rows(
    "SELECT name FROM sqlite_master WHERE type='table'
       AND name NOT LIKE 'sqlite_%' ORDER BY name",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  ))
  list.try_fold(tables, [], fn(keyed, table) {
    use columns <- result.try(columns(db, table))
    case
      !list.contains(kept, table)
      && list.any(columns, fn(column) { column.name == "session" })
    {
      True -> Ok([table, ..keyed])
      False -> Ok(keyed)
    }
  })
  |> result.map(list.reverse)
}

type Column {
  Column(name: String, kind: String, required: Bool, rowid: Bool)
}

fn columns(
  db: sqlight.Connection,
  table: String,
) -> Result(List(Column), String) {
  albedo_sqlite.rows(
    "SELECT name, upper(type), \"notnull\", dflt_value IS NULL, pk
       FROM pragma_table_info(?)",
    on: db,
    with: [sqlight.text(table)],
    expecting: {
      use name <- decode.field(0, decode.string)
      use kind <- decode.field(1, decode.string)
      use not_null <- decode.field(2, decode.int)
      use no_default <- decode.field(3, decode.int)
      use pk <- decode.field(4, decode.int)
      decode.success(Column(
        name:,
        kind:,
        // SQLite lets a non-integer primary key be NULL; give it a value.
        required: { not_null == 1 || pk > 0 } && no_default == 1,
        rowid: pk == 1 && kind == "INTEGER",
      ))
    },
  )
}

/// One row of `table` for `session`, with a value in every column that
/// needs one. `n` keeps the two sessions' values apart under unique keys.
fn seed(
  db: sqlight.Connection,
  table: String,
  session: String,
  n: Int,
) -> Result(Nil, String) {
  use columns <- result.try(columns(db, table))
  use definition <- result.try(definition(db, table))
  let filled =
    list.filter(columns, fn(column) {
      column.name == "session" || { column.required && !column.rowid }
    })
  let sql =
    // A trigger may already have written the row (an epoch per bot).
    "INSERT OR IGNORE INTO \""
    <> table
    <> "\" ("
    <> string.join(
      list.map(filled, fn(column) { "\"" <> column.name <> "\"" }),
      ",",
    )
    <> ") VALUES ("
    <> string.join(list.map(filled, fn(_) { "?" }), ",")
    <> ")"
  let values =
    list.map(filled, fn(column) {
      case column.name {
        "session" -> sqlight.text(session)
        _ ->
          case allowed(definition, column.name) {
            Ok(literal) -> literal
            Error(Nil) -> value(column.kind, n)
          }
      }
    })
  albedo_sqlite.rows(sql, on: db, with: values, expecting: decode.success(Nil))
  |> result.replace(Nil)
  |> result.map_error(fn(error) { table <> ": " <> error })
}

/// Deletes the rows `PRAGMA foreign_key_check` reports, by rowid, or by
/// the unmatched key in a table without one.
fn drop_orphans(db: sqlight.Connection) -> Result(Nil, String) {
  use orphans <- result.try(
    albedo_sqlite.rows(
      "SELECT DISTINCT c.\"table\", c.rowid, k.\"table\", k.\"from\", k.\"to\"
       FROM pragma_foreign_key_check c
       JOIN pragma_foreign_key_list(c.\"table\") k ON k.id = c.fkid",
      on: db,
      with: [],
      expecting: {
        use table <- decode.field(0, decode.string)
        use rowid <- decode.field(1, decode.optional(decode.int))
        use parent <- decode.field(2, decode.string)
        use from <- decode.field(3, decode.string)
        use to <- decode.field(4, decode.optional(decode.string))
        decode.success(#(table, rowid, parent, from, to))
      },
    ),
  )
  list.try_each(orphans, fn(orphan) {
    let #(table, rowid, parent, from, to) = orphan
    case rowid {
      Some(rowid) ->
        albedo_sqlite.run(
          "DELETE FROM \"" <> table <> "\" WHERE rowid=?",
          on: db,
          with: [sqlight.int(rowid)],
        )
      None ->
        albedo_sqlite.run(
          "DELETE FROM \""
            <> table
            <> "\" WHERE \""
            <> from
            <> "\" NOT IN (SELECT \""
            <> option.unwrap(to, "rowid")
            <> "\" FROM \""
            <> parent
            <> "\" WHERE \""
            <> option.unwrap(to, "rowid")
            <> "\" IS NOT NULL)",
          on: db,
          with: [],
        )
    }
  })
}

/// The table's `CREATE TABLE` statement.
fn definition(db: sqlight.Connection, table: String) -> Result(String, String) {
  albedo_sqlite.rows(
    "SELECT sql FROM sqlite_master WHERE type='table' AND name=?",
    on: db,
    with: [sqlight.text(table)],
    expecting: decode.field(0, decode.string, decode.success),
  )
  |> albedo_sqlite.first(missing: table <> " has no definition")
}

/// The first value a `CHECK(column IN (...))` in `definition` allows.
fn allowed(definition: String, column: String) -> Result(sqlight.Value, Nil) {
  use #(_, after) <- result.try(
    list.find_map(["(", " ", ","], fn(before) {
      string.split_once(definition, before <> column <> " IN (")
    }),
  )
  case after {
    "'" <> rest -> {
      use #(text, _) <- result.map(string.split_once(rest, "'"))
      sqlight.text(text)
    }
    _ -> {
      use #(number, _) <- result.try(
        list.find_map([",", ")"], string.split_once(after, _)),
      )
      int.parse(string.trim(number)) |> result.map(sqlight.int)
    }
  }
}

/// A value of the column's declared type. Text is a JSON object so columns
/// checked with `json_valid` accept it.
fn value(kind: String, n: Int) -> sqlight.Value {
  case
    string.contains(kind, "INT"),
    string.contains(kind, "BLOB"),
    string.contains(kind, "REAL")
  {
    True, _, _ -> sqlight.int(n)
    _, True, _ -> sqlight.blob(<<"{}":utf8>>)
    _, _, True -> sqlight.float(int.to_float(n))
    _, _, _ -> sqlight.text("{\"n\":" <> int.to_string(n) <> "}")
  }
}

fn counts(
  ledger: store.Store,
  tables: List(String),
  session: String,
) -> List(#(String, Int)) {
  list.map(tables, fn(table) {
    let assert Ok([count]) =
      store.query(ledger, fn(db) {
        albedo_sqlite.rows(
          "SELECT count(*) FROM \"" <> table <> "\" WHERE session=?",
          on: db,
          with: [sqlight.text(session)],
          expecting: decode.field(0, decode.int, decode.success),
        )
      })
    #(table, count)
  })
}

type ForeignKey {
  ForeignKey(
    parent: String,
    from: String,
    to: Option(String),
    on_delete: String,
  )
}

fn foreign_keys(
  db: sqlight.Connection,
  table: String,
) -> Result(List(ForeignKey), String) {
  albedo_sqlite.rows(
    "SELECT \"table\", \"from\", \"to\", upper(on_delete)
       FROM pragma_foreign_key_list(?)",
    on: db,
    with: [sqlight.text(table)],
    expecting: {
      use parent <- decode.field(0, decode.string)
      use from <- decode.field(1, decode.string)
      use to <- decode.field(2, decode.optional(decode.string))
      use on_delete <- decode.field(3, decode.string)
      decode.success(ForeignKey(parent:, from:, to:, on_delete:))
    },
  )
}

/// Every table reachable from `sessions(id)` via one or more `ON DELETE CASCADE`
/// foreign keys (direct or transitive).
fn cascade_reachable_tables(
  db: sqlight.Connection,
) -> Result(List(String), String) {
  use tables <- result.try(albedo_sqlite.rows(
    "SELECT name FROM sqlite_master WHERE type='table'
       AND name NOT LIKE 'sqlite_%' ORDER BY name",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  ))
  use table_fks <- result.try(
    list.try_map(tables, fn(table) {
      use fks <- result.map(foreign_keys(db, table))
      #(table, fks)
    }),
  )
  let direct =
    list.fold(table_fks, set.new(), fn(acc, entry) {
      let #(table, fks) = entry
      case table != "sessions" && list.any(fks, is_sessions_cascade) {
        True -> set.insert(acc, table)
        False -> acc
      }
    })
  let reachable = expand_cascade_closure(table_fks, direct)
  Ok(set.to_list(reachable) |> list.sort(string.compare))
}

fn is_sessions_cascade(fk: ForeignKey) -> Bool {
  fk.parent == "sessions"
  && fk.on_delete == "CASCADE"
  && { fk.to == Some("id") || fk.to == None }
}

fn expand_cascade_closure(
  table_fks: List(#(String, List(ForeignKey))),
  reachable: Set(String),
) -> Set(String) {
  let next =
    list.fold(table_fks, reachable, fn(acc, entry) {
      let #(table, fks) = entry
      let cascades_from_reachable =
        list.any(fks, fn(fk) {
          fk.on_delete == "CASCADE" && set.contains(acc, fk.parent)
        })
      case table != "sessions" && cascades_from_reachable {
        True -> set.insert(acc, table)
        False -> acc
      }
    })
  case set.size(next) == set.size(reachable) {
    True -> next
    False -> expand_cascade_closure(table_fks, next)
  }
}

fn seed_cascade_fixture(
  ledger: store.Store,
  tables: List(String),
) -> Result(Nil, String) {
  let table_set = set.from_list(tables)
  store.query(ledger, fn(db) {
    use _ <- result.try(albedo_sqlite.exec("PRAGMA foreign_keys=OFF", on: db))
    use _ <- result.try(
      list.try_each(tables, fn(table) {
        use _ <- result.try(seed_cascade(db, table, table_set, "doomed", 1))
        seed_cascade(db, table, table_set, "survivor", 2)
      }),
    )
    use _ <- result.try(drop_orphans(db))
    albedo_sqlite.exec("PRAGMA foreign_keys=ON", on: db)
  })
}

fn seed_cascade(
  db: sqlight.Connection,
  table: String,
  cascade_tables: Set(String),
  session: String,
  n: Int,
) -> Result(Nil, String) {
  use columns <- result.try(columns(db, table))
  use fks <- result.try(foreign_keys(db, table))
  use definition <- result.try(definition(db, table))
  let cascade_fk_cols =
    list.filter_map(fks, fn(fk) {
      case
        fk.on_delete == "CASCADE"
        && {
          fk.parent == "sessions" || set.contains(cascade_tables, fk.parent)
        }
      {
        True -> Ok(#(fk.from, fk))
        False -> Error(Nil)
      }
    })
  let filled =
    list.filter(columns, fn(column) {
      let is_cascade_col =
        list.any(cascade_fk_cols, fn(entry) { entry.0 == column.name })
      column.name == "session"
      || is_cascade_col
      || { column.required && !column.rowid }
    })
  let sql =
    "INSERT OR IGNORE INTO \""
    <> table
    <> "\" ("
    <> string.join(
      list.map(filled, fn(column) { "\"" <> column.name <> "\"" }),
      ",",
    )
    <> ") VALUES ("
    <> string.join(list.map(filled, fn(_) { "?" }), ",")
    <> ")"
  let values =
    list.map(filled, fn(column) {
      cascade_column_value(column, cascade_fk_cols, definition, session, n)
    })
  albedo_sqlite.rows(sql, on: db, with: values, expecting: decode.success(Nil))
  |> result.replace(Nil)
  |> result.map_error(fn(error) { table <> ": " <> error })
}

fn cascade_column_value(
  column: Column,
  cascade_fk_cols: List(#(String, ForeignKey)),
  definition: String,
  session: String,
  n: Int,
) -> sqlight.Value {
  let fk = list.key_find(cascade_fk_cols, column.name)
  case column.name, fk {
    "session", _ -> sqlight.text(session)
    _, Ok(ForeignKey(parent: "sessions", ..)) -> sqlight.text(session)
    _, Ok(ForeignKey(to: Some("session"), ..)) -> sqlight.text(session)
    _, _ ->
      case allowed(definition, column.name) {
        Ok(literal) -> literal
        Error(Nil) -> value(column.kind, n)
      }
  }
}

fn seed_work_parent_child(ledger: store.Store) -> Result(Int, String) {
  store.query(ledger, fn(db) {
    use parent_id <- result.try(
      albedo_sqlite.rows(
        "INSERT INTO work(title, session, cwd) VALUES('doomed-parent', 'doomed', '/tmp') RETURNING id",
        on: db,
        with: [],
        expecting: decode.field(0, decode.int, decode.success),
      )
      |> albedo_sqlite.first(missing: "inserted parent work id"),
    )
    albedo_sqlite.rows(
      "INSERT INTO work(title, parent, session, cwd) VALUES('survivor-child', ?, 'survivor', '/tmp') RETURNING id",
      on: db,
      with: [sqlight.int(parent_id)],
      expecting: decode.field(0, decode.int, decode.success),
    )
    |> albedo_sqlite.first(missing: "inserted child work id")
  })
}

fn work_state_after_clean(
  ledger: store.Store,
  survivor_work_id: Int,
) -> #(Int, Int, Option(Int)) {
  let assert Ok([doomed_count]) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT count(*) FROM work WHERE session='doomed'",
        on: db,
        with: [],
        expecting: decode.field(0, decode.int, decode.success),
      )
    })
  let assert Ok([#(survivor_count, parent)]) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT count(*), max(parent) FROM work WHERE id=?",
        on: db,
        with: [sqlight.int(survivor_work_id)],
        expecting: {
          use count <- decode.field(0, decode.int)
          use parent <- decode.field(1, decode.optional(decode.int))
          decode.success(#(count, parent))
        },
      )
    })
  #(doomed_count, survivor_count, parent)
}

fn total_counts(
  ledger: store.Store,
  tables: List(String),
) -> List(#(String, Int)) {
  list.map(tables, fn(table) {
    let assert Ok([count]) =
      store.query(ledger, fn(db) {
        albedo_sqlite.rows(
          "SELECT count(*) FROM \"" <> table <> "\"",
          on: db,
          with: [],
          expecting: decode.field(0, decode.int, decode.success),
        )
      })
    #(table, count)
  })
}

fn deleted_tables(
  before: List(#(String, Int)),
  after: List(#(String, Int)),
) -> List(String) {
  list.zip(before, after)
  |> list.filter_map(fn(pair) {
    let #(#(table, count_before), #(_, count_after)) = pair
    case count_after < count_before {
      True -> Ok(table)
      False -> Error(Nil)
    }
  })
}
