//// `albedo_sqlite.close` owns closing SQLite connections so unreferenced
//// statements are finalized before calling `sqlight.close`. Calling
//// `sqlight.close` directly outside `albedo_sqlite` leaves connections open
//// until GC finalizes statements.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/list
import glinter/rule

const owner = "albedo_sqlite"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_sqlite_close",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { path != owner })
      case unchecked {
        False -> []
        True ->
          expressions.member_references(module, "sqlight", "sqlight", "close")
          |> list.map(fn(location) {
            rule.error(
              message: "sqlight.close leaves unfinalized statements open",
              details: "Use albedo_sqlite.close so unreferenced statements are finalized before closing the connection.",
              location:,
            )
          })
      }
    },
  )
}
