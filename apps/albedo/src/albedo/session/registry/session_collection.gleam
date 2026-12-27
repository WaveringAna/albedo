//// Bounded durable session selection. A page's membership, metadata and
//// family validator are read in one snapshot; live fields are
//// supplied separately by already running actors.

import albedo/generated/sql/session/registry/session_collection_sql
import albedo/platform/refusal.{type Refusal}
import albedo/platform/settings/live_output
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_lookup
import albedo/records/storage/sessions/session_prompts
import albedo/session/registry/session_search
import albedo/workspace/worktree
import albedo_model as types
import albedo_sdk/prompts
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sqlite/template.{type Predicate}
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Filter {
  Filter(
    parent: Option(String),
    family: Option(String),
    started_by: Option(String),
    workspace: Option(String),
    search: Option(String),
    archived: Option(Bool),
    acp: Option(Bool),
    worktree: Option(Bool),
    pinned: Option(Bool),
    children: Option(Bool),
    empty: Option(Bool),
    frequent: Bool,
    include_ids: Option(List(String)),
    exclude_ids: List(String),
  )
}

pub type Key =
  session_collection_sql.CollectionPageRow

/// Reconstruct a key from a collection cursor's wire fields.
pub fn key(id id: String, opens opens: Int, activity activity: Int) -> Key {
  session_collection_sql.CollectionPageRow(id:, opens:, activity:)
}

pub type Item {
  Item(
    info: session_info.Info,
    configuration: session_configuration.Configuration,
    automatic_name: String,
    family: family.Facts,
    created_at: Option(Int),
    activity_at: Option(Int),
    preview: conversation.Preview,
    search_match: Option(String),
    blocking_reason: Option(String),
    current_request: Option(mail.Request),
    acp: Bool,
    moved: Option(String),
    pending_move: Option(#(String, String)),
  )
}

pub type Page {
  Page(items: List(Item), next: Option(Key), family: Option(family.Facts))
}

fn value_clause(
  value: Option(a),
  predicate: String,
  encode: fn(a) -> sqlight.Value,
) -> Predicate {
  case value {
    None -> #("", [])
    Some(value) -> #(predicate, [encode(value)])
  }
}

pub fn page(
  ledger: store.Store,
  filter: Filter,
  after: Option(Key),
  limit: Int,
) -> Result(Page, Refusal) {
  store.snapshot(ledger, fn(db) {
    let limit = int.clamp(limit, 1, 200)
    use selected <- result.try(select_in(db, filter, after, limit + 1))
    let #(session_search.Matches(rows, excerpts), group) = selected
    let shown = list.take(rows, limit)
    use items <- result.try(load_items_in(db, shown, excerpts))
    Ok(Page(
      items,
      case list.length(rows) > limit {
        False -> None
        True -> list.last(shown) |> option.from_result
      },
      group,
    ))
  })
}

fn load_items_in(
  db: sqlight.Connection,
  shown: List(Key),
  excerpts: Dict(String, String),
) -> Result(List(Item), Refusal) {
  case shown {
    [] -> Ok([])
    _ -> {
      let ids =
        json.to_string(json.array(shown, fn(key) { json.string(key.id) }))
      use rows <- result.try(
        session_collection_sql.page_rows(db:, ids:) |> refusal.storage,
      )
      use selection_rows <- result.try(
        session_collection_sql.page_selection(db:, ids:) |> refusal.storage,
      )
      use blocking_rows <- result.try(
        session_collection_sql.page_blocking(db:, ids:) |> refusal.storage,
      )
      use move_rows <- result.try(
        session_collection_sql.page_pending_moves(
          db:,
          checklist_state: "checklist",
          ids:,
        )
        |> refusal.storage,
      )
      let child_ids =
        list.filter_map(rows, fn(row) {
          case row.parent {
            Some(_) -> Ok(row.id)
            None -> Error(Nil)
          }
        })
      use #(roots, requests) <- result.try(load_child_extras_in(db, child_ids))
      let selections = group_selections(selection_rows)
      let blocking = group_blocking(blocking_rows)
      let pending_moves = group_pending_moves(move_rows)
      list.try_map(rows, fn(row) {
        build_item(
          row,
          selections,
          blocking,
          pending_moves,
          roots,
          requests,
          excerpts,
        )
      })
    }
  }
}

fn load_child_extras_in(
  db: sqlight.Connection,
  child_ids: List(String),
) -> Result(
  #(Dict(String, #(String, Int)), Dict(String, mail.Request)),
  Refusal,
) {
  case child_ids {
    [] -> Ok(#(dict.new(), dict.new()))
    _ -> {
      let ids = json.to_string(json.array(child_ids, json.string))
      use root_rows <- result.try(
        session_collection_sql.page_roots(db:, ids:) |> refusal.storage,
      )
      use request_rows <- result.try(
        session_collection_sql.page_parent_requests(db:, ids:)
        |> refusal.storage,
      )
      let roots =
        list.fold(root_rows, dict.new(), fn(acc, row) {
          dict.insert(acc, row.session, #(row.root_id, row.family_revision))
        })
      let requests =
        list.fold(request_rows, dict.new(), fn(acc, row) {
          dict.insert(acc, row.session, mail.Request(row.id, row.preview))
        })
      Ok(#(roots, requests))
    }
  }
}

fn group_selections(
  rows: List(session_collection_sql.PageSelectionRow),
) -> Dict(String, session_configuration.Selection) {
  // Legacy rows come last, so they still win on a shared key.
  list.fold(rows, dict.new(), fn(acc, row) {
    let current =
      dict.get(acc, row.session)
      |> result.lazy_unwrap(session_configuration.empty_selection)
    dict.insert(
      acc,
      row.session,
      session_configuration.choose(
        current,
        row.kind,
        row.candidate,
        row.enabled != 0,
      ),
    )
  })
}

fn group_blocking(
  rows: List(session_collection_sql.PageBlockingRow),
) -> Dict(String, String) {
  list.fold(rows, dict.new(), fn(acc, row) {
    case row.blocking_reason {
      Some(reason) -> dict.insert(acc, row.session, reason)
      None -> acc
    }
  })
}

fn group_pending_moves(
  rows: List(session_collection_sql.PagePendingMoveRow),
) -> Dict(String, #(String, String)) {
  list.fold(rows, dict.new(), fn(acc, row) {
    case dict.has_key(acc, row.session) {
      True -> acc
      False -> dict.insert(acc, row.session, #(row.id, row.target))
    }
  })
}

fn build_item(
  row: session_collection_sql.PageSessionRow,
  selections: Dict(String, session_configuration.Selection),
  blocking: Dict(String, String),
  pending_moves: Dict(String, #(String, String)),
  roots: Dict(String, #(String, Int)),
  requests: Dict(String, mail.Request),
  excerpts: Dict(String, String),
) -> Result(Item, Refusal) {
  use metadata <- result.try(
    session_prompts.decode_metadata_with_legacy(
      row.persona_metadata,
      row.has_legacy_compaction != 0,
    )
    |> refusal.storage,
  )
  let selected_prompts = option.then(metadata, fn(value) { value.prompts })
  let assistant_name = option.then(metadata, fn(value) { value.assistant_name })
  let info = row_info(row, selected_prompts, assistant_name)
  let family_facts = row_family(row, roots)
  let selection =
    dict.get(selections, row.id)
    |> result.lazy_unwrap(session_configuration.empty_selection)
  let automatic_name =
    session_configuration.clean_name(row.automatic_name) |> option.unwrap("")
  let configuration =
    session_configuration.Configuration(
      row.id,
      option.then(row.name, session_configuration.clean_name),
      automatic_name,
      row.workspace,
      row.provider,
      row.model,
      row.effort,
      row.tier,
      row.fast != 0,
      row.cyber_access,
      row.context_window,
      row.revision,
      family_facts,
      session_configuration.Preferences(
        row.pinned != 0,
        row.pin_order,
        row.archived != 0,
        row.opens,
      ),
      selection,
      selected_prompts,
      assistant_name,
      live_output.chosen(row.live_output),
    )
  let preview =
    conversation.Preview(
      row.preview_text,
      row.transcript_count,
      row.preview_truncated != 0,
    )
  Ok(Item(
    info:,
    configuration:,
    automatic_name:,
    family: family_facts,
    created_at: row.created,
    activity_at: row.activity,
    preview:,
    search_match: dict.get(excerpts, row.id) |> option.from_result,
    blocking_reason: dict.get(blocking, row.id) |> option.from_result,
    current_request: dict.get(requests, row.id) |> option.from_result,
    acp: row.acp == 1,
    moved: row.moved,
    pending_move: dict.get(pending_moves, row.id) |> option.from_result,
  ))
}

fn row_info(
  row: session_collection_sql.PageSessionRow,
  prompts: Option(prompts.Metadata),
  assistant_name: Option(String),
) -> session_info.Info {
  session_info.Info(
    row.id,
    row.info_title,
    row.cwd,
    row.provider,
    row.model,
    case row.protocol {
      "responses" -> types.Responses
      _ -> types.ChatCompletions
    },
    session_info.parse_stage(row.stage)
      |> result.unwrap(session_info.Interrupted),
    row.last_assistant_at,
    row.effort,
    row.tier,
    row.fast != 0,
    row.cyber_access,
    prompts,
    assistant_name,
  )
}

fn row_family(
  row: session_collection_sql.PageSessionRow,
  roots: Dict(String, #(String, Int)),
) -> family.Facts {
  let #(root_id, revision) =
    dict.get(roots, row.id) |> result.unwrap(#(row.id, row.family_revision))
  let member = case row.parent, row.family_name, row.family_depth {
    Some(parent), Some(name), Some(depth) ->
      Some(identity.Member(
        row.id,
        parent,
        name,
        depth,
        row.family_closed_at != None,
      ))
    _, _, _ -> None
  }
  family.Facts(
    root_id,
    member,
    revision,
    row.role,
    row.started_by,
    row.peer_closed_at != None,
  )
}

/// Read membership in one snapshot, without loading live observations.
pub fn ids(
  ledger: store.Store,
  filter: Filter,
) -> Result(List(String), Refusal) {
  store.snapshot(ledger, fn(db) {
    case filter.search {
      None -> {
        use #(predicates, _) <- result.try(filter_in(db, filter))
        session_collection_sql.filtered_ids(db:, predicates:) |> refusal.storage
      }
      Some(_) -> {
        use #(matches, _) <- result.map(select_in(
          db,
          filter,
          None,
          9_223_372_036_854_775_807,
        ))
        list.map(matches.keys, fn(key) { key.id })
      }
    }
  })
}

pub fn workspaces(
  ledger: store.Store,
  worktree: Option(Bool),
) -> Result(List(session_collection_sql.WorkspacesRow), String) {
  store.reading(ledger, fn(db) {
    session_collection_sql.workspaces(
      db:,
      predicates: worktree_predicates(worktree),
      importing: session_info.stage_name(session_info.Importing),
    )
  })
}

fn worktree_predicates(wanted: Option(Bool)) -> List(Predicate) {
  case wanted {
    None -> []
    Some(wanted) -> {
      let prefix = sqlight.text(worktree.base_dir() <> "/")
      [
        #(session_collection_sql.worktree_predicate, [
          prefix,
          prefix,
          sqlight.bool(wanted),
        ]),
      ]
    }
  }
}

// Optional predicates are composed here so an indexed parent or ID filter
// can drive the query directly. Parameter-guarded ORs force a session scan.
fn filter_in(
  db: sqlight.Connection,
  filter: Filter,
) -> Result(#(List(Predicate), Option(family.Facts)), Refusal) {
  use group <- result.try(case filter.family {
    None -> Ok(None)
    Some(id) -> {
      use _ <- result.try(session_lookup.info_in(db, id))
      family.capture_in(db, id) |> result.map(Some) |> refusal.storage
    }
  })
  use _ <- result.try(case filter.parent {
    None -> Ok(Nil)
    Some(id) -> session_lookup.info_in(db, id) |> result.replace(Nil)
  })
  use _ <- result.try(case filter.started_by {
    None -> Ok(Nil)
    Some(id) -> session_lookup.info_in(db, id) |> result.replace(Nil)
  })
  let group_clause = case group {
    None -> #("", [])
    Some(group) -> #(session_collection_sql.family_predicate, [
      sqlight.text(group.root_id),
    ])
  }
  let include =
    value_clause(
      filter.include_ids,
      session_collection_sql.include_predicate,
      ids_value,
    )
  let exclude = case filter.exclude_ids {
    [] -> #("", [])
    values -> #(session_collection_sql.exclude_predicate, [
      ids_value(values),
    ])
  }
  let clauses = [
    #(session_collection_sql.visible_stage_predicate, [
      sqlight.text(session_info.stage_name(session_info.Importing)),
    ]),
    group_clause,
    value_clause(
      filter.parent,
      session_collection_sql.parent_predicate,
      sqlight.text,
    ),
    case filter.started_by {
      None -> #("", [])
      Some(id) -> #(session_collection_sql.started_by_predicate, [
        sqlight.text(id),
        sqlight.text(id),
      ])
    },
    value_clause(
      filter.workspace,
      session_collection_sql.workspace_predicate,
      sqlight.text,
    ),
    value_clause(
      filter.archived,
      session_collection_sql.archived_predicate,
      sqlight.bool,
    ),
    value_clause(filter.acp, session_collection_sql.acp_predicate, sqlight.bool),
    value_clause(
      filter.pinned,
      session_collection_sql.pinned_predicate,
      sqlight.bool,
    ),
    value_clause(
      filter.children,
      session_collection_sql.children_predicate,
      sqlight.bool,
    ),
    value_clause(
      filter.empty,
      session_collection_sql.empty_predicate,
      sqlight.bool,
    ),
    include,
    exclude,
  ]
  Ok(#(
    list.filter(clauses, fn(clause) { clause.0 != "" })
      |> list.append(worktree_predicates(filter.worktree)),
    group,
  ))
}

fn ids_value(values: List(String)) -> sqlight.Value {
  sqlight.text(json.to_string(json.array(values, json.string)))
}

fn select_in(
  db: sqlight.Connection,
  filter: Filter,
  after: Option(Key),
  limit: Int,
) -> Result(#(session_search.Matches, Option(family.Facts)), Refusal) {
  use selection <- result.try(filter_in(db, filter))
  let #(predicates, group) = selection
  let cursor = case after, filter.frequent {
    None, _ -> []
    Some(key), False -> [
      #(session_collection_sql.recent_cursor, [
        sqlight.int(key.activity),
        sqlight.int(key.activity),
        sqlight.text(key.id),
      ]),
    ]
    Some(key), True -> [
      #(session_collection_sql.frequent_cursor, [
        sqlight.int(key.opens),
        sqlight.int(key.opens),
        sqlight.int(key.activity),
        sqlight.int(key.activity),
        sqlight.text(key.id),
      ]),
    ]
  }
  let predicates = list.append(predicates, cursor)
  let select = case filter.frequent {
    True -> session_collection_sql.filtered_frequent
    False -> session_collection_sql.filtered_recent
  }
  let metadata = case filter.search {
    None -> predicates
    Some(text) -> [
      #(
        session_collection_sql.search_predicate,
        list.repeat(sqlight.text(text), 4),
      ),
      ..predicates
    ]
  }
  use keys <- result.try(select(db, metadata, limit) |> refusal.storage)
  let candidates = fn(ids) {
    let include = #(session_collection_sql.include_predicate, [ids_value(ids)])
    select(db, [include, ..predicates], list.length(ids))
  }
  use matches <- result.map(
    session_search.merge(db, filter.search, keys, limit, candidates)
    |> refusal.storage,
  )
  #(matches, group)
}
