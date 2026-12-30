import albedo_ext_work/generated/sql/ledger_sql
import albedo_sdk/links
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import albedo_sqlite
import albedo_wire.{type Patch, Keep, Set}
import albedo_wire/work as wire
import gleam/bool
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Item {
  Item(
    id: Int,
    title: String,
    notes: String,
    status: wire.WorkItemStatus,
    parent: Option(Int),
    sessions: List(String),
    run: Option(String),
    revision: Int,
    /// Where the item was filed: this workspace, or one linked with it.
    workspace: String,
    created_at: String,
    updated_at: String,
  )
}

pub type Error {
  Invalid(String)
  NotFound
  Conflict
  Storage(String)
}

/// the http api and the stored run each have room for one session
pub fn primary(item: Item) -> Option(String) {
  option.from_result(list.first(item.sessions))
}

pub fn assign(item: Item, sessions: List(String), run: Patch(String)) -> Item {
  let #(sessions, run) = case run, item.run, item.sessions {
    Set(id), _, _ -> #(sessions, Some(id))
    Keep, Some(_), [owner, ..] ->
      case list.contains(sessions, owner) {
        True -> #([owner, ..sessions], item.run)
        False -> #(sessions, None)
      }
    _, _, _ -> #(sessions, None)
  }
  Item(..item, sessions: list.unique(sessions), run:)
}

fn item_from_row(
  row: ledger_sql.ItemRow,
  others: List(String),
) -> Result(Item, String) {
  use status <- result.try(
    wire.work_item_status_from_string(row.status)
    |> result.replace_error("invalid stored status"),
  )
  Ok(Item(
    row.id,
    row.title,
    row.notes,
    status,
    row.parent,
    case row.session {
      Some(session) -> [session, ..others]
      None -> []
    },
    row.run,
    row.revision,
    row.cwd,
    row.created_at,
    row.updated_at,
  ))
}

fn items_from_rows(
  db: sqlight.Connection,
  rows: List(ledger_sql.ItemRow),
) -> Result(List(Item), String) {
  use <- bool.guard(rows == [], Ok([]))
  let ids = json.array(rows, fn(row) { json.int(row.id) }) |> json.to_string
  use links <- result.try(ledger_sql.links_for_items(db:, ids:))
  let groups = list.reverse(links) |> list.group(fn(link) { link.work_id })
  list.try_map(rows, fn(row) {
    let others = dict.get(groups, row.id) |> result.unwrap([])
    item_from_row(row, list.map(others, fn(link) { link.session }))
  })
}

const legacy_cwd = "__albedo_legacy__"

pub fn reattribute_workspace(
  db: sqlight.Connection,
  from_workspace: String,
  from_path: String,
  to_origin: String,
) -> Result(Nil, String) {
  use tables <- result.try(ledger_sql.find_work_table(db: db))
  case tables {
    [] -> Ok(Nil)
    _ ->
      ledger_sql.update_workspace_origin(
        db: db,
        to_origin: to_origin,
        from_workspace: from_workspace,
        from_path: from_path,
      )
  }
}

fn valid_cwd(cwd: String) -> Result(Nil, Error) {
  use <- bool.guard(
    when: cwd == legacy_cwd || cwd == "",
    return: Error(Invalid("reserved or empty cwd")),
  )
  Ok(Nil)
}

fn encode_ids(ids: List(String)) -> String {
  json.array(ids, json.string) |> json.to_string
}

fn find(
  db: sqlight.Connection,
  origins: Origins,
  cwd: String,
  id: Int,
) -> Result(List(Item), Error) {
  ledger_sql.find(
    db: db,
    workspaces: encode_ids(links.members(db, origins, cwd)),
    id: id,
  )
  |> result.try(items_from_rows(db, _))
  |> result.map_error(Storage)
}

/// Keyset pagination. No unbounded ledger dumps into a model context.
pub fn list(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  after: Int,
  limit: Int,
) -> Result(List(Item), Error) {
  use _ <- result.try(valid_cwd(cwd))
  case after < 0 || limit < 1 || limit > 200 {
    True -> Error(Invalid("after >= 0 and 1 <= limit <= 200 required"))
    False ->
      storage.snapshot(store, fn(db) {
        case links.members(db, origins, cwd) {
          [workspace] ->
            ledger_sql.list_in_workspace(db:, workspace:, after:, limit:)
          group ->
            ledger_sql.list(db:, workspaces: encode_ids(group), after:, limit:)
        }
        |> result.try(items_from_rows(db, _))
        |> result.map_error(Storage)
      })
  }
}

pub fn get(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  id: Int,
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  storage.snapshot(store, find(_, origins, cwd, id))
  |> albedo_sqlite.first(missing: NotFound)
}

pub fn create(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  title: String,
  notes: String,
  parent: Option(Int),
) -> Result(Item, Error) {
  create_assigned(store, origins, cwd, title, notes, parent, None, None)
}

pub fn create_assigned(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  title: String,
  notes: String,
  parent: Option(Int),
  session: Option(String),
  run: Option(String),
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  use _ <- result.try(validate(title, notes, session, run))
  storage.query(store, fn(db) {
    use _ <- result.try(case parent {
      None -> Ok(Nil)
      Some(parent_id) ->
        find(db, origins, cwd, parent_id)
        |> albedo_sqlite.first(missing: NotFound)
        |> result.replace(Nil)
    })
    ledger_sql.create_assigned(
      db: db,
      cwd: cwd,
      title: title,
      notes: notes,
      parent: parent,
      session: session,
      run: run,
    )
    |> result.try(list.try_map(_, item_from_row(_, [])))
    |> result.map_error(Storage)
  })
  |> albedo_sqlite.first(missing: NotFound)
}

pub fn update(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  item: Item,
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  use _ <- result.try(validate(item.title, item.notes, primary(item), item.run))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(
      find(db, origins, cwd, item.id) |> albedo_sqlite.first(missing: NotFound),
    )
    use <- bool.guard(current.revision != item.revision, Error(Conflict))
    use <- bool.guard(
      current.parent != item.parent,
      Error(Invalid("parent cannot change")),
    )
    use row <- result.try(
      ledger_sql.update(
        db:,
        title: item.title,
        notes: item.notes,
        status: wire.work_item_status_to_string(item.status),
        session: primary(item),
        run: item.run,
        workspace: current.workspace,
        id: item.id,
        revision: item.revision,
      )
      |> result.map_error(Storage)
      |> albedo_sqlite.first(missing: Conflict),
    )
    let others = list.drop(item.sessions, 1)
    use _ <- result.try(case current.sessions == item.sessions {
      True -> Ok(Nil)
      False -> replace_links(db, item.id, others) |> result.map_error(Storage)
    })
    item_from_row(row, others) |> result.map_error(Storage)
  })
}

fn replace_links(
  db: sqlight.Connection,
  id: Int,
  others: List(String),
) -> Result(Nil, String) {
  use _ <- result.try(ledger_sql.remove_links(db:, id:))
  case others {
    [] -> Ok(Nil)
    _ -> ledger_sql.add_links(db:, id:, sessions: encode_ids(others))
  }
}

/// Remove one item at the revision the caller last saw. An item with children
/// stays: its sub-items would lose their parent.
pub fn delete(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  id: Int,
  revision: Int,
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use existing <- result.try(find(db, origins, cwd, id))
    use children <- result.try(
      ledger_sql.child_exists(db:, id:)
      |> result.map_error(Storage),
    )
    case existing, children {
      [], _ -> Error(NotFound)
      _, [_, ..] -> Error(Invalid("remove its sub-items first"))
      [current, ..], [] if current.revision != revision -> Error(Conflict)
      [current, ..], [] -> {
        use _ <- result.try(
          ledger_sql.remove_links(db:, id:) |> result.map_error(Storage),
        )
        ledger_sql.delete_item_at_revision(
          db: db,
          workspace: current.workspace,
          id: id,
          revision: revision,
        )
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: Conflict)
        |> result.replace(current)
      }
    }
  })
}

fn validate(
  title: String,
  notes: String,
  session: Option(a),
  run: Option(b),
) -> Result(Nil, Error) {
  use <- bool.guard(
    when: string.trim(title) == ""
      || string.code_unit_size(title) > 4096
      || string.code_unit_size(notes) > 32_768,
    return: Error(Invalid(
      "title must be nonempty and <= 4096 bytes; notes <= 32768 bytes",
    )),
  )
  case session, run {
    None, Some(_) -> Error(Invalid("a run requires a session"))
    _, _ -> Ok(Nil)
  }
}

pub fn to_json(item: Item) -> json.Json {
  json.object([
    #("id", json.int(item.id)),
    #("title", json.string(item.title)),
    #("notes", json.string(item.notes)),
    #("status", wire.encode_work_item_status(item.status)),
    #("parent", json.nullable(item.parent, json.int)),
    #("sessions", json.array(item.sessions, json.string)),
    #("run", json.nullable(item.run, json.string)),
    #("revision", json.int(item.revision)),
    #("workspace", json.string(item.workspace)),
  ])
}

pub const tables = ["work", "work_sessions"]

/// promote the next owner first or delete_session_items will drop shared work
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use tables <- result.try(ledger_sql.find_work_table(db: db))
  case tables {
    [] -> Ok(Nil)
    _ -> {
      use _ <- result.try(ledger_sql.forget_session(db:, session: Some(session)))
      use _ <- result.try(ledger_sql.delete_session_links(db:, session:))
      ledger_sql.delete_session_items(db: db, session: session)
    }
  }
}

/// The sidebar reads only the twelve active records it can display.
pub fn active(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
) -> Result(List(Item), Error) {
  use _ <- result.try(valid_cwd(cwd))
  storage.snapshot(store, fn(db) {
    case links.members(db, origins, cwd) {
      [workspace] -> ledger_sql.active_in_workspace(db:, workspace:)
      group -> ledger_sql.active(db:, workspaces: encode_ids(group))
    }
    |> result.try(items_from_rows(db, _))
    |> result.map_error(Storage)
  })
}
