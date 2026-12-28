//// The skills each session loaded: one row per skill name, kept until the
//// session is deleted. A session's catalog bounds how many names it can
//// load, so a session holds at most a few hundred rows.

import albedo_clock
import albedo_ext_skills/generated/sql/loads_sql
import albedo_sdk/skills/catalog
import albedo_sdk/storage
import gleam/list
import gleam/option
import gleam/result

pub type Loaded {
  Loaded(load: catalog.Load, count: Int, first_at: Int, last_at: Int)
}

/// The table skills keeps: each session's loaded skills.
pub const tables = ["skill_loads"]

/// Notes one load; loading a skill again counts it and keeps where the
/// newest load found it.
pub fn record(
  handle: storage.Storage,
  session: String,
  load: catalog.Load,
) -> Result(Nil, String) {
  let now = albedo_clock.system_seconds()
  storage.writing(handle, loads_sql.record(
    db: _,
    session: session,
    name: load.name,
    scope: catalog.scope_name(load.scope),
    source: load.source,
    now: now,
  ))
}

/// The session's loaded skills in the order it first loaded them.
pub fn list(
  handle: storage.Storage,
  session: String,
) -> Result(List(Loaded), String) {
  storage.reading(handle, loads_sql.list(db: _, session: session))
  |> result.map(
    list.map(_, fn(row) {
      Loaded(
        catalog.Load(
          row.name,
          catalog.parse_scope(row.scope)
            |> option.from_result
            |> option.unwrap(catalog.User),
          row.source,
        ),
        row.count,
        row.first_at,
        row.last_at,
      )
    }),
  )
}
