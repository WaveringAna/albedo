//// The `/storage` report pages sessions by id (http_resources.page_after).
//// Sessions are added and deleted between page requests; a walk must never
//// show one twice, must show every session that existed for the whole
//// walk, and must show them in order. A defect, such as an offset cursor,
//// repeats or skips sessions when one changes mid-walk.

import albedo/http/configuration/http_resources
import albedo_property
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import qcheck.{type Generator}

/// Changes made before each page request: ids added and ids deleted.
type Change {
  Change(add: List(Int), delete: List(Int))
}

pub fn a_walk_shows_each_lasting_session_once_in_order_test() -> Nil {
  use #(initial, changes, limit) <- albedo_property.run(
    300,
    qcheck.tuple3(
      qcheck.generic_list(qcheck.bounded_int(0, 30), qcheck.bounded_int(0, 12)),
      qcheck.generic_list(change(), qcheck.bounded_int(0, 12)),
      qcheck.bounded_int(1, 3),
    ),
  )
  let start = set.from_list(initial)
  let #(seen, lasting) = walk(start, changes, None, limit, [], start, 100)
  assert list.length(seen) == set.size(set.from_list(seen))
  assert list.sort(seen, string.compare) == seen
  assert set.is_subset(set.map(lasting, name), set.from_list(seen))
}

/// Requests pages until none follow, applying one change before each page
/// after the first. Answers the ids shown and the ids present throughout.
fn walk(
  sessions: set.Set(Int),
  changes: List(Change),
  after: Option(String),
  limit: Int,
  seen: List(String),
  lasting: set.Set(Int),
  pages: Int,
) -> #(List(String), set.Set(Int)) {
  // Each page moves past at least one of at most 31 ids.
  assert pages > 0 as "the walk never ended"
  let items =
    set.to_list(sessions) |> list.map(name) |> list.sort(string.compare)
  let #(shown, more) =
    http_resources.page_after(items, fn(id) { id }, after, limit)
  let seen = list.append(seen, shown)
  case more, list.last(shown) {
    True, Ok(last) -> {
      let #(change, rest) = case changes {
        [change, ..rest] -> #(change, rest)
        [] -> #(Change([], []), [])
      }
      let sessions =
        set.difference(
          set.union(sessions, set.from_list(change.add)),
          set.from_list(change.delete),
        )
      let lasting = set.difference(lasting, set.from_list(change.delete))
      walk(sessions, rest, Some(last), limit, seen, lasting, pages - 1)
    }
    _, _ -> #(seen, lasting)
  }
}

/// Ids pad to two digits, so string order is numeric order.
fn name(n: Int) -> String {
  string.pad_start(int.to_string(n), 2, "0")
}

fn change() -> Generator(Change) {
  let ids =
    qcheck.generic_list(qcheck.bounded_int(0, 30), qcheck.bounded_int(0, 2))
  qcheck.map2(ids, ids, Change)
}
