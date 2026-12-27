//// `sessions.in_origins` against a linear model: which sessions a linked
//// workspace group reaches, and in what order. Links keeps the first 200
//// notifications it sends, so a lost order drops the newest sessions. The
//// query is SQL, so only a real SQLite connection can observe it.

import albedo/records/storage/sessions/session_rows
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_property
import albedo_sdk/store
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import qcheck
import sqlight

const schema =
  "
CREATE TABLE sessions(id TEXT PRIMARY KEY, cwd TEXT NOT NULL, stage TEXT NOT NULL, activity_seq INTEGER);
CREATE TABLE worktrees(id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL, workspace TEXT NOT NULL, repo TEXT NOT NULL, origin TEXT NOT NULL, kind TEXT NOT NULL, created_at INTEGER NOT NULL) WITHOUT ROWID;
"

/// Two checkouts that do not overlap, so each cwd has one origin.
const checkouts = [
  #("x", "/wt/x", "/wt/x/sub", "/a"),
  #("y", "/wt/y", "/wt/y", "/b"),
]

const places = [
  "/a", "/b", "/a/sub", "/wt/x", "/wt/x/sub", "/wt/xy", "/wt/y", "/wt/y/deep",
]

type Session {
  Session(cwd: String, importing: Bool, activity: Option(Int))
}

fn session() -> qcheck.Generator(Session) {
  use cwd, importing, activity <- qcheck.map3(
    qcheck.from_generators(qcheck.return("/a"), list.map(places, qcheck.return)),
    qcheck.from_generators(qcheck.return(False), [
      qcheck.return(False),
      qcheck.return(True),
    ]),
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(qcheck.bounded_int(0, 4), Some),
    ]),
  )
  Session(cwd:, importing:, activity:)
}

fn origin_of(cwd: String, recorded: List(Bool)) -> String {
  list.zip(checkouts, recorded)
  |> list.find_map(fn(pair) {
    let #(#(_, path, workspace, origin), present) = pair
    case
      present
      && {
        cwd == path || cwd == workspace || string.starts_with(cwd, path <> "/")
      }
    {
      True -> Ok(origin)
      False -> Error(Nil)
    }
  })
  |> option.from_result
  |> option.unwrap(cwd)
}

/// Newest activity first, as SQLite orders `DESC`: no activity last, then
/// the later insert first.
fn newer(left: #(Int, Session), right: #(Int, Session)) -> order.Order {
  case { left.1 }.activity, { right.1 }.activity {
    Some(a), Some(b) if a != b -> int.compare(b, a)
    Some(_), None -> order.Lt
    None, Some(_) -> order.Gt
    _, _ -> int.compare(right.0, left.0)
  }
}

pub fn in_origins_matches_a_model_in_activity_order_test() -> Nil {
  let assert Ok(ledger) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let rows = session_rows.operations()
  let wanted =
    qcheck.from_generators(qcheck.return(["/a"]), [
      qcheck.return(["/b"]),
      qcheck.return(["/a", "/b"]),
      qcheck.return(["/a/sub", "/b"]),
    ])
  use #(sessions, recorded, origins) <- albedo_property.run(
    150,
    qcheck.tuple3(
      qcheck.generic_list(session(), qcheck.bounded_int(0, 14)),
      qcheck.fixed_length_list_from(qcheck.bool(), 2),
      wanted,
    ),
  )
  let assert Ok(Nil) = store_fixture.write(ledger, "DELETE FROM sessions", [])
  let assert Ok(Nil) = store_fixture.write(ledger, "DELETE FROM worktrees", [])
  seed_checkouts(ledger, recorded)
  let numbered = list.index_map(sessions, fn(item, index) { #(index, item) })
  list.each(numbered, fn(pair) {
    let #(index, item) = pair
    let assert Ok(Nil) =
      store_fixture.write(ledger, "INSERT INTO sessions VALUES(?, ?, ?, ?)", [
        sqlight.text("s" <> int.to_string(index)),
        sqlight.text(item.cwd),
        sqlight.text(case item.importing {
          True -> "importing"
          False -> "idle"
        }),
        sqlight.nullable(sqlight.int, item.activity),
      ])
    Nil
  })
  let expected =
    numbered
    |> list.filter(fn(pair) { !{ pair.1 }.importing })
    |> list.sort(newer)
    |> list.filter_map(fn(pair) {
      let origin = origin_of({ pair.1 }.cwd, recorded)
      case list.contains(origins, origin) {
        True -> Ok(#("s" <> int.to_string(pair.0), origin))
        False -> Error(Nil)
      }
    })
  assert store.reading(ledger, rows.in_origins(_, origins)) == Ok(expected)
}

fn seed_checkouts(ledger: store.Store, recorded: List(Bool)) -> Nil {
  list.zip(checkouts, recorded)
  |> list.each(fn(pair) {
    let #(#(name, path, workspace, origin), present) = pair
    case present {
      False -> Nil
      True -> {
        let assert Ok(Nil) =
          store_fixture.write(
            ledger,
            "INSERT INTO worktrees VALUES(?, ?, ?, ?, '/repo', ?, 'git', 0)",
            [
              sqlight.text(name),
              sqlight.text(name),
              sqlight.text(path),
              sqlight.text(workspace),
              sqlight.text(origin),
            ],
          )
        Nil
      }
    }
  })
}
