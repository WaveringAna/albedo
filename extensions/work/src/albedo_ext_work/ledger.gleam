import albedo_ext_work/generated/sql/ledger_sql
import albedo_sdk/links
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import albedo_sqlite
import albedo_wire/work as wire
import gleam/bool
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
    session: Option(String),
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

fn item_from_row(row: ledger_sql.ItemRow) -> Result(Item, String) {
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
    row.session,
    row.run,
    row.revision,
    row.cwd,
    row.created_at,
    row.updated_at,
  ))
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

fn encode_workspaces(workspaces: List(String)) -> String {
  json.array(workspaces, json.string) |> json.to_string
}

fn find(
  db: sqlight.Connection,
  origins: Origins,
  cwd: String,
  id: Int,
) -> Result(List(Item), Error) {
  ledger_sql.find(
    db: db,
    workspaces: encode_workspaces(links.members(db, origins, cwd)),
    id: id,
  )
  |> result.try(list.try_map(_, item_from_row))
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
            ledger_sql.list(
              db:,
              workspaces: encode_workspaces(group),
              after:,
              limit:,
            )
        }
        |> result.try(list.try_map(_, item_from_row))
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
    |> result.try(list.try_map(_, item_from_row))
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
  use _ <- result.try(validate(item.title, item.notes, item.session, item.run))
  storage.query(store, fn(db) {
    use existing <- result.try(find(db, origins, cwd, item.id))
    case existing {
      [] -> Error(NotFound)
      [current, ..] if current.parent != item.parent ->
        Error(Invalid("parent cannot change"))
      [current, ..] -> {
        ledger_sql.update(
          db: db,
          title: item.title,
          notes: item.notes,
          status: wire.work_item_status_to_string(item.status),
          session: item.session,
          run: item.run,
          workspace: current.workspace,
          id: item.id,
          revision: item.revision,
        )
        |> result.try(list.try_map(_, item_from_row))
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: Conflict)
      }
    }
  })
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
    use existing <- result.try(find(db, origins, cwd, id))
    use children <- result.try(
      ledger_sql.child_exists(db:, id:)
      |> result.map_error(Storage),
    )
    case existing, children {
      [], _ -> Error(NotFound)
      _, [_, ..] -> Error(Invalid("remove its sub-items first"))
      [current, ..], [] if current.revision != revision -> Error(Conflict)
      [current, ..], [] ->
        ledger_sql.delete_item_at_revision(
          db: db,
          workspace: current.workspace,
          id: id,
          revision: revision,
        )
        |> result.try(list.try_map(_, item_from_row))
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: Conflict)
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
    #("session", json.nullable(item.session, json.string)),
    #("run", json.nullable(item.run, json.string)),
    #("revision", json.int(item.revision)),
    #("workspace", json.string(item.workspace)),
  ])
}

/// The table work keeps: every work item.
pub const tables = ["work"]

/// Removes the session's items inside the deletion transaction. Children
/// assigned elsewhere or unassigned remain in their workspace as root items.
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use tables <- result.try(ledger_sql.find_work_table(db: db))
  case tables {
    [] -> Ok(Nil)
    _ -> {
      use _ <- result.try(ledger_sql.forget_session(db: db, session: session))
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
      group -> ledger_sql.active(db:, workspaces: encode_workspaces(group))
    }
    |> result.try(list.try_map(_, item_from_row))
    |> result.map_error(Storage)
  })
}
