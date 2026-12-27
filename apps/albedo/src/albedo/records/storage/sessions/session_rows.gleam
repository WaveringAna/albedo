//// The reads of the `sessions` table that core injects for the SDK
//// (`core_tables.Sessions`), and the session metadata core reads itself.
//// `albedo/records/history/conversation` owns the table's schema and migrations;
//// `sdk/sessions` and `sdk/history` check a caller's capabilities before
//// they call these.

import albedo/generated/sql/records/storage/sessions/session_rows/info_sql
import albedo/generated/sql/records/storage/sessions/session_rows_sql
import albedo/records/storage/sessions/session_prompts
import albedo_model as types
import albedo_sdk/core_tables
import albedo_sdk/session_info.{
  type AgentSnapshot, type ContextUse, type Info, type Names, type Standing,
  type Summary, AgentSnapshot, ContextUse, Info, Names, Standing, Summary,
}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import sqlight

/// The operations `core_store.tables` gathers.
pub fn operations() -> core_tables.Sessions {
  core_tables.Sessions(
    names:,
    summaries:,
    find:,
    all:,
    occupied:,
    standing:,
    importing:,
    info:,
    listing:,
    acp_marker:,
    context_use:,
    prompts_metadata: session_prompts.read_metadata_in,
    prompt_snapshot: session_prompts.read_in,
    assistant_name: session_prompts.read_assistant_name_in,
    agent_snapshots:,
    counts_by_cwd:,
    in_origins:,
  )
}

fn to_info(row: info_sql.InfoRow) -> Result(Info, String) {
  use metadata <- result.try(session_prompts.decode_metadata_with_legacy(
    row.persona_metadata,
    row.has_legacy_compaction != 0,
  ))
  Ok(Info(
    row.id,
    row.title,
    row.cwd,
    row.provider,
    row.model,
    case row.protocol {
      "responses" -> types.Responses
      _ -> types.ChatCompletions
    },
    // An unrecognised stored stage is treated as a turn that did not finish.
    session_info.parse_stage(row.stage)
      |> result.unwrap(session_info.Interrupted),
    row.last_assistant_at,
    row.effort,
    row.tier,
    row.fast != 0,
    row.cyber_access,
    option.then(metadata, fn(value) { value.prompts }),
    option.then(metadata, fn(value) { value.assistant_name }),
  ))
}

/// The session's metadata on the caller's connection, or `None` when it has
/// no row or a transfer is still importing it.
pub fn info(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(Info), String) {
  use rows <- result.try(info_sql.info(
    db:,
    id:,
    importing: session_info.stage_name(session_info.Importing),
  ))
  case list.first(rows) {
    Error(Nil) -> Ok(None)
    Ok(row) -> to_info(row) |> result.map(Some)
  }
}

/// All visible sessions in activity order.
pub fn list_visible(db: sqlight.Connection) -> Result(List(Info), String) {
  use rows <- result.try(info_sql.list_sessions(
    db:,
    importing: session_info.stage_name(session_info.Importing),
  ))
  list.try_map(rows, to_info)
}

/// `info` with a missing session as the error `session not found`. A
/// session a transfer is still importing is not found until it activates.
pub fn read_info(db: sqlight.Connection, id: String) -> Result(Info, String) {
  use found <- result.try(info(db, id))
  option.to_result(found, "session not found")
}

fn listing(
  db: sqlight.Connection,
  workspace: String,
  open_only: Bool,
  top_level_only: Bool,
) -> Result(List(#(Info, String)), String) {
  let open_predicate = case open_only {
    False -> []
    True -> [#(info_sql.open_only, [])]
  }
  let root_predicate = case top_level_only {
    False -> []
    True -> [#(info_sql.roots_only, [])]
  }
  use rows <- result.try(info_sql.listing(
    db:,
    importing: session_info.stage_name(session_info.Importing),
    workspace:,
    predicates: list.append(open_predicate, root_predicate),
  ))
  list.try_map(rows, fn(row) {
    to_info(row)
    |> result.map(fn(info) { #(info, row.family_name) })
  })
}

fn acp_marker(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  session_rows_sql.acp_marker(db:, session:)
  |> result.map(fn(rows) {
    case rows {
      [row] if row.acp == 1 -> Some(row.acp_overlay_identities)
      _ -> None
    }
  })
}

fn context_use(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(ContextUse), String) {
  session_rows_sql.context_use(db:, session:)
  |> result.map(fn(rows) {
    list.first(rows)
    |> option.from_result
    |> option.map(fn(row) {
      ContextUse(row.pinned == Some(1), row.usage_prompt_tokens)
    })
  })
}

fn id_list(ids: List(String)) -> String {
  json.to_string(json.array(ids, json.string))
}

fn summary(row: session_rows_sql.SessionSummaryRow) -> Summary {
  Summary(
    Names(row.id, row.given, row.family, row.title),
    row.cwd,
    row.workspace,
  )
}

fn names(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(Names), String) {
  session_rows_sql.names(db:, ids: id_list(ids))
  |> result.map(
    list.map(_, fn(row) { Names(row.id, row.given, row.family, row.title) }),
  )
}

fn summaries(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(Summary), String) {
  session_rows_sql.summaries(db:, ids: id_list(ids))
  |> result.map(list.map(_, summary))
}

fn find(
  db: sqlight.Connection,
  key: String,
) -> Result(Option(Summary), String) {
  session_rows_sql.find(db:, key:)
  |> result.map(fn(found) {
    list.first(found) |> option.from_result |> option.map(summary)
  })
}

fn all(db: sqlight.Connection) -> Result(List(Summary), String) {
  session_rows_sql.all_summaries(db:)
  |> result.map(list.map(_, summary))
}

fn occupied(db: sqlight.Connection, workspace: String) -> Result(Bool, String) {
  session_rows_sql.occupied(db:, workspace:)
  |> result.map(fn(found) { found != [] })
}

fn standing(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(Standing), String) {
  session_rows_sql.standing(db:, session:)
  |> result.map(fn(found) {
    list.first(found)
    |> option.from_result
    |> option.map(fn(row) { Standing(row.importing != 0, row.moved != 0) })
  })
}

fn importing(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(Set(String), String) {
  session_rows_sql.importing(db:, ids: id_list(ids))
  |> result.map(set.from_list)
}

fn agent_snapshots(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(AgentSnapshot), String) {
  use rows <- result.try(session_rows_sql.agent_snapshots(
    db:,
    ids: id_list(ids),
  ))
  list.try_map(rows, fn(row) {
    use metadata <- result.try(session_prompts.decode_metadata_with_legacy(
      row.persona_metadata,
      row.has_legacy_compaction != 0,
    ))
    Ok(AgentSnapshot(
      id: row.id,
      name: row.name,
      cwd: row.cwd,
      role: row.role,
      started_by: row.started_by,
      pinned: row.pinned != 0,
      prompt_tokens: row.prompt_tokens,
      prompts: option.then(metadata, fn(value) { value.prompts }),
      assistant_name: option.then(metadata, fn(value) { value.assistant_name }),
      parent: row.parent,
      parent_name: row.parent_name,
      depth: row.depth,
      closed: row.closed != 0,
    ))
  })
}

fn counts_by_cwd(
  db: sqlight.Connection,
  workspaces: List(String),
) -> Result(List(#(String, Int)), String) {
  session_rows_sql.counts_by_cwd(db:, workspaces: id_list(workspaces))
  |> result.map(list.map(_, fn(row) { #(row.cwd, row.count) }))
}

fn in_origins(
  db: sqlight.Connection,
  origins: List(String),
) -> Result(List(#(String, String)), String) {
  session_rows_sql.in_origins(db:, origins: id_list(origins))
  |> result.map(list.map(_, fn(row) { #(row.id, row.origin) }))
}
