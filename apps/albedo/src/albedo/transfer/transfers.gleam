//// Session transfer between daemons: the source exports one consistent
//// snapshot as segments, the target stages and verifies them, inactive.
////
//// Nothing here starts a turn, a schedule, a hook or a bot: staged segments
//// are files under `$ALBEDO_HOME/transfers/<id>/`, and a transfer's receipt is
//// one `transfers` row per role. Each owner declares its tables and files
//// (`sdk/transfer`); this module never names an extension's table.

import albedo/generated/sql/history/conversation_sql
import albedo/generated/sql/session/family_sql
import albedo/generated/sql/storage/session_rows_sql
import albedo/generated/sql/transfer/transfers_sql
import albedo_sdk/session_info
import albedo_sqlite
import albedo_sqlite/identifier
import albedo_sqlite/schema

import albedo/kernel/cell_storage
import albedo/session/inbox
import albedo/storage/migrations/pending_inputs_inbox
import albedo/transfer/codec
import albedo/transfer/transfer_files
import albedo_clock
import albedo_protect
import albedo_sdk/core_tables
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sdk/transfer.{type Adapter, type Occurrence, type Segment}
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Why a transfer step was refused: a stable code and words for a person.
pub type Refusal {
  Refusal(code: String, detail: String)
}

pub type Kind {
  Rows
  File
}

pub type Entry {
  Entry(kind: Kind, segment: Segment)
}

/// What a source exported: the sessions, the transcript position it reached
/// and every segment, in the order a target applies them.
pub type Manifest {
  Manifest(
    id: String,
    origin: String,
    root: String,
    workspace: String,
    sessions: List(String),
    watermark: Int,
    entries: List(Entry),
  )
}

/// A staged import: its state, how many bytes of each segment arrived, its
/// root session, what could not be restored and the last error, if any.
pub type Status {
  Status(
    state: TransferState,
    received: List(Int),
    bytes: Int,
    session: String,
    lost: List(String),
    error: Option(Refusal),
  )
}

/// The relatives the moved sessions left on the source, which the import
/// records as it goes live so "parent" and their names keep resolving here:
/// the source's identity (`origin`) and host, and one stub per relative.
pub type Family {
  Family(origin: String, host: String, stubs: List(Stub))
}

/// A moved `session`'s relative `member` on the source, its `relation`
/// (parent, child or sibling) and the name the session addresses it by.
pub type Stub {
  Stub(session: String, member: String, relation: String, name: String)
}

/// What a source asks a target's activation for: its transfer protocol,
/// what each session runs on there (session, profile, model), the sessions
/// to switch profile (session, profile) and their relatives on the source.
/// `unfit` names the sessions to take on their own profile even when they
/// can't run there yet. A source from before that rule names a profile it
/// guessed for a session that stored none, so any other session must fit.
pub type ActivateRequest {
  ActivateRequest(
    protocol: Int,
    sessions: List(#(String, String, String)),
    profiles: List(#(String, String)),
    family: Family,
    unfit: List(String),
  )
}

pub fn encode_activate_request(request: ActivateRequest) -> String {
  json.object([
    #("protocol", json.int(request.protocol)),
    // In the session, where a target from before the rule skips it: that one
    // refuses a body with a field it does not know.
    #(
      "sessions",
      json.array(request.sessions, fn(want) {
        json.object([
          #("allow_unfit", json.bool(list.contains(request.unfit, want.0))),
          ..want_fields(want)
        ])
      }),
    ),
    #(
      "profiles",
      json.object(
        list.map(request.profiles, fn(pair) { #(pair.0, json.string(pair.1)) }),
      ),
    ),
    #("family", encode_family(request.family)),
  ])
  |> json.to_string
}

pub fn activate_request_decoder() -> decode.Decoder(ActivateRequest) {
  use protocol <- decode.field("protocol", decode.int)
  use sessions <- decode.field("sessions", decode.list(want_decoder()))
  use unfit <- decode.field("sessions", decode.list(unfit_decoder()))
  use profiles <- decode.optional_field(
    "profiles",
    [],
    decode.dict(decode.string, decode.string) |> decode.map(dict.to_list),
  )
  use family <- decode.optional_field(
    "family",
    Family("", "", []),
    family_decoder(),
  )
  decode.success(ActivateRequest(
    protocol,
    sessions,
    profiles,
    family,
    option.values(unfit),
  ))
}

/// One session's (id, profile, model) as a source names it.
pub fn want_decoder() -> decode.Decoder(#(String, String, String)) {
  use session <- decode.field("session_id", decode.string)
  use profile <- decode.field("profile", decode.string)
  use model <- decode.field("model", decode.string)
  decode.success(#(session, profile, model))
}

/// The session's id when its entry allows it to be taken unfit.
fn unfit_decoder() -> decode.Decoder(Option(String)) {
  use session <- decode.field("session_id", decode.string)
  use allowed <- decode.optional_field("allow_unfit", False, decode.bool)
  decode.success(case allowed {
    True -> Some(session)
    False -> None
  })
}

fn want_json(want: #(String, String, String)) -> json.Json {
  json.object(want_fields(want))
}

fn want_fields(want: #(String, String, String)) -> List(#(String, json.Json)) {
  [
    #("session_id", json.string(want.0)),
    #("profile", json.string(want.1)),
    #("model", json.string(want.2)),
  ]
}

/// Which side of a transfer this daemon holds: the export it made or the
/// import it staged. Each has its own row, directory and state.
pub type TransferRole {
  Export
  Import
}

fn role_name(role: TransferRole) -> String {
  case role {
    Export -> "export"
    Import -> "import"
  }
}

fn parse_role(name: String) -> Result(TransferRole, Nil) {
  case name {
    "export" -> Ok(Export)
    "import" -> Ok(Import)
    _ -> Error(Nil)
  }
}

/// Where a transfer is. An export only ever is `Exported`; an import goes
/// from staging to ready, then through importing and installing to active.
pub type TransferState {
  Exported
  Staging
  Ready
  Importing
  Installing
  Active
}

/// The stored and wire spelling of a state.
pub fn state_name(state: TransferState) -> String {
  case state {
    Exported -> "exported"
    Staging -> "staging"
    Ready -> "ready"
    Importing -> "importing"
    Installing -> "installing"
    Active -> "active"
  }
}

pub fn parse_state(name: String) -> Result(TransferState, Nil) {
  case name {
    "exported" -> Ok(Exported)
    "staging" -> Ok(Staging)
    "ready" -> Ok(Ready)
    "importing" -> Ok(Importing)
    "installing" -> Ok(Installing)
    "active" -> Ok(Active)
    _ -> Error(Nil)
  }
}

/// Inactive staging older than this is removed.
const expiry_ms = 604_800_000

/// Concurrent inactive staging may not exceed this, beyond the first transfer.
const staging_quota = 4_294_967_296

const free_margin = 1_073_741_824

/// What a source delivered after its export, recorded on the target so the
/// schedule due scan, webhook intake and discord delivery skip it there.
/// The reads `core_store.tables` gathers for `sdk/transfer`.
pub fn operations() -> core_tables.Transfers {
  core_tables.Transfers(occurrence:)
}

fn occurrence(
  connection: sqlight.Connection,
  kind: String,
  origin: String,
  key: String,
) -> Result(Option(Option(String)), String) {
  transfers_sql.occurrence(db: connection, kind: kind, origin: origin, key: key)
  |> albedo_sqlite.optional_first
}

/// The transfers ledger, created with the core schema; `expire` runs after it.
pub fn initialise(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(transfers_sql.create_transfers(db:))
    transfers_sql.upgrade_transfers(db:) |> result.replace(Nil)
  })
}

fn directory(home: String, id: String, role: TransferRole) -> String {
  home <> "/transfers/" <> id <> "/" <> role_name(role)
}

// ---- source ----------------------------------------------------------------

/// Exports `session` and its same-workspace descendants once per transfer id;
/// a repeat answers the same manifest. Every session must be at rest.
pub fn export(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  session: String,
) -> Result(Manifest, Refusal) {
  use _ <- result.try(valid_id(id))
  use prior <- result.try(receipt(ledger, id, Export))
  case prior {
    Some(#(intent, _, manifest)) if intent == session ->
      decode_manifest(manifest)
    Some(_) ->
      Error(Refusal(
        "transfer_conflict",
        "this transfer id already exported another session",
      ))
    None -> {
      use origin <- result.try(native(transfer_files.identity(home)))
      let dir = directory(home, id, Export)
      use _ <- result.try(native(transfer_files.remove_tree(dir)))
      use _ <- result.try(native(transfer_files.ensure_dir(dir)))
      let exported =
        store.snapshot(ledger, fn(db) {
          use #(root, workspace, sessions) <- result.try(scope(db, session))
          use watermark <- result.try(watermark(db, sessions))
          let scope = transfer.Scope(home, sessions, workspace)
          use images <- result.try(images(db, adapters, scope))
          use rows <- result.try(export_rows(db, adapters, scope, images, dir))
          use files <- result.try(export_files(
            adapters,
            scope,
            dir,
            list.length(rows),
          ))
          Ok(Manifest(
            id,
            origin,
            root,
            workspace,
            sessions,
            watermark,
            list.append(rows, files),
          ))
        })
      case exported {
        Error(refusal) -> {
          let _removed = transfer_files.remove_tree(dir)
          Error(refusal)
        }
        Ok(manifest) -> {
          let now = albedo_clock.system_ms()
          use _ <- result.try(
            store.writing(ledger, transfers_sql.export(
              db: _,
              id: id,
              role: role_name(Export),
              intent: session,
              state: state_name(Exported),
              manifest: encode_manifest(manifest),
              bytes: total_bytes(manifest),
              created_at: now,
              updated_at: now,
            ))
            |> native,
          )
          Ok(manifest)
        }
      }
    }
  }
}

/// What `export` would list for `session`, without the data: each owner's
/// tables with their versions and this daemon's columns, and one file entry
/// for each owner that carries files and no tables but has files to send,
/// as a target's `check` takes them. It reads the tables' declarations and
/// asks those owners for their files.
pub fn shape(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  session: String,
) -> Result(List(Entry), Refusal) {
  store.snapshot(ledger, fn(db) {
    use #(_, workspace, sessions) <- result.try(scope(db, session))
    let scope = transfer.Scope(home, sessions, workspace)
    use rows <- result.try(
      adapters
      |> list.flat_map(fn(adapter) {
        list.map(adapter.tables, fn(table) { #(adapter.name, table) })
      })
      |> list.try_map(fn(item) {
        let #(owner, table) = item
        codec.shape(table, owner, db)
        |> result.map(Entry(Rows, _))
        |> result.map_error(fn(reason) {
          Refusal("export_failed", owner <> "/" <> table.name <> ": " <> reason)
        })
      }),
    )
    // An owner with tables is checked through them; one with only files is
    // checked as staging checks a file's owner.
    use files <- result.map(
      adapters
      |> list.filter(fn(adapter) { adapter.tables == [] })
      |> list.try_map(fn(adapter) {
        adapter.files(scope)
        |> result.map(fn(found) {
          case found {
            [] -> []
            [first, ..] -> [
              Entry(
                File,
                transfer.Segment(
                  adapter.name,
                  file_name(first),
                  0,
                  [],
                  0,
                  0,
                  "",
                ),
              ),
            ]
          }
        })
        |> result.map_error(fn(reason) {
          Refusal("export_failed", adapter.name <> " files: " <> reason)
        })
      })
      |> result.map(list.flatten),
    )
    list.append(rows, files)
  })
}

fn file_name(file: transfer.File) -> String {
  case file {
    transfer.OnDisk(name, _) | transfer.Contents(name, _) -> name
  }
}

/// The body of a target's `POST /transfers/check`: the shape and the
/// (session, profile, model) each session would run on there.
pub fn encode_shape(
  entries: List(Entry),
  wants: List(#(String, String, String)),
) -> String {
  json.object([
    #("protocol", json.int(transfer.protocol)),
    #("sessions", json.array(wants, want_json)),
    #(
      "segments",
      json.array(entries, fn(entry) {
        let segment = entry.segment
        json.object([
          #(
            "kind",
            json.string(case entry.kind {
              Rows -> "rows"
              File -> "file"
            }),
          ),
          #("owner", json.string(segment.owner)),
          #("name", json.string(segment.name)),
          #("version", json.int(segment.version)),
          #("columns", json.array(segment.columns, json.string)),
        ])
      }),
    ),
  ])
  |> json.to_string
}

/// Whether this daemon would stage what `text` (`encode_shape`) describes,
/// refusing as `stage` would. It reads only table columns: no receipt,
/// directory, expiry or space check.
pub fn check(
  ledger: store.Store,
  adapters: List(Adapter),
  quarantined: List(String),
  text: String,
) -> Result(Nil, Refusal) {
  let entry = {
    use kind <- decode.field("kind", decode.string)
    use owner <- decode.field("owner", decode.string)
    use name <- decode.field("name", decode.string)
    use version <- decode.field("version", decode.int)
    use columns <- decode.field("columns", decode.list(decode.string))
    let segment = transfer.Segment(owner, name, version, columns, 0, 0, "")
    case kind {
      "rows" -> decode.success(Entry(Rows, segment))
      "file" -> decode.success(Entry(File, segment))
      _ -> decode.failure(Entry(File, segment), "kind")
    }
  }
  let shape = {
    use protocol <- decode.field("protocol", decode.int)
    use entries <- decode.field("segments", decode.list(entry))
    decode.success(#(protocol, entries))
  }
  case json.parse(text, shape) {
    Ok(#(protocol, entries)) if protocol == transfer.protocol ->
      admits(adapters, quarantined, columns(ledger), entries)
    Ok(#(protocol, _)) ->
      Error(Refusal(
        "transfer_protocol",
        "the source speaks transfer protocol "
          <> int.to_string(protocol)
          <> "; this daemon speaks "
          <> int.to_string(transfer.protocol),
      ))
    Error(_) -> Error(Refusal("invalid_request", "the shape does not parse"))
  }
}

/// Whether every entry's owner is this daemon's and, for rows, its table,
/// version and columns, `columns` naming a table's columns here. An owner
/// that is one of `quarantined` failed to load here; one that is not was
/// never built in.
pub fn admits(
  adapters: List(Adapter),
  quarantined: List(String),
  columns: fn(String) -> Result(List(String), Refusal),
  entries: List(Entry),
) -> Result(Nil, Refusal) {
  list.try_each(entries, known(columns, adapters, quarantined, _))
}

fn columns(ledger: store.Store) -> fn(String) -> Result(List(String), Refusal) {
  fn(table) {
    store.reading(ledger, schema.column_names(db: _, table_name: table))
    |> native
  }
}

/// The manifest an export recorded, as the text a target is given.
pub fn exported(ledger: store.Store, id: String) -> Result(String, Refusal) {
  use prior <- result.try(receipt(ledger, id, Export))
  case prior {
    Some(#(_, _, manifest)) -> Ok(manifest)
    None -> Error(not_found())
  }
}

/// At most one chunk of an exported segment, from `offset`.
pub fn export_chunk(
  ledger: store.Store,
  home: String,
  id: String,
  index: Int,
  offset: Int,
) -> Result(BitArray, Refusal) {
  use text <- result.try(exported(ledger, id))
  use manifest <- result.try(decode_manifest(text))
  use _ <- result.try(entry_at(manifest, index))
  codec.read_chunk(segment_path(home, id, Export, index, ".seg"), offset)
  |> native
}

/// The session and its same-workspace descendants: the root's id and
/// workspace and every id, or `session_busy` naming one mid-turn.
pub fn scope(
  db: sqlight.Connection,
  session: String,
) -> Result(#(String, String, List(String)), Refusal) {
  use rows <- result.try(
    transfers_sql.scope(db: db, id: session)
    |> result.map(
      list.map(_, fn(row) {
        let id = row.id
        let cwd = row.cwd
        let stage = row.stage
        #(id, cwd, stage)
      }),
    )
    |> native,
  )
  case rows {
    [] -> Error(Refusal("session_not_found", "session not found"))
    [#(root, workspace, _), ..] ->
      case list.find(rows, fn(row) { row.2 != "idle" }) {
        Ok(#(busy, _, _)) ->
          Error(Refusal(
            "session_busy",
            "session " <> busy <> " is mid-turn; it moves once the turn ends",
          ))
        Error(_) -> Ok(#(root, workspace, list.map(rows, fn(row) { row.0 })))
      }
  }
}

fn watermark(
  db: sqlight.Connection,
  sessions: List(String),
) -> Result(Int, Refusal) {
  list.try_fold(sessions, 0, fn(highest, session) {
    conversation_sql.transcript_head(db: db, session: session)
    |> albedo_sqlite.first(missing: "transcript unavailable")
    |> result.map(int.max(highest, _))
  })
  |> native
}

/// The image hashes every owner's rows name, for `transfer_images(hash)`,
/// with those the moved sessions' kernel cells name. Core owns the kernel
/// journal and its connection-taking reads, so it collects the cells'
/// hashes itself rather than the adapter that carries their rows.
fn images(
  db: sqlight.Connection,
  adapters: List(Adapter),
  scope: transfer.Scope,
) -> Result(List(String), Refusal) {
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.images(db, scope)
      |> result.map_error(fn(reason) {
        Refusal("export_failed", adapter.name <> " images: " <> reason)
      })
    }),
  )
  use cells <- result.try(
    cell_storage.export_image_hashes(db, scope.sessions)
    |> result.map_error(fn(reason) {
      Refusal("export_failed", "kernel cell images: " <> reason)
    }),
  )
  Ok(list.unique(list.flatten([cells, ..owned])))
}

/// Every owner's tables, owners in order and each owner's tables as declared.
fn export_rows(
  db: sqlight.Connection,
  adapters: List(Adapter),
  scope: transfer.Scope,
  images: List(String),
  dir: String,
) -> Result(List(Entry), Refusal) {
  adapters
  |> list.flat_map(fn(adapter) {
    list.map(adapter.tables, fn(table) { #(adapter, table) })
  })
  |> list.index_map(fn(item, index) { #(index, item) })
  |> list.try_map(fn(indexed) {
    let #(index, #(adapter, table)) = indexed
    let owner = adapter.name
    let of_table = fn(entries: List(#(String, String))) {
      list.filter_map(entries, fn(entry) {
        case entry.0 == table.name {
          True -> Ok(entry.1)
          False -> Error(Nil)
        }
      })
    }
    let path = dir <> "/" <> int.to_string(index) <> ".seg"
    albedo_protect.guarded(fn() {
      use segment <- result.try(codec.export_redacted(
        table,
        owner,
        db,
        scope.sessions,
        scope.workspace,
        images,
        path,
        unbounded,
        of_table(adapter.redacted),
        of_table(adapter.disabled),
      ))
      transfer_files.private(path) |> result.replace(segment)
    })
    |> result.map(Entry(Rows, _))
    |> result.map_error(fn(reason) {
      Refusal("export_failed", owner <> "/" <> table.name <> ": " <> reason)
    })
  })
}

const unbounded = 9_223_372_036_854_775_807

fn export_files(
  adapters: List(Adapter),
  scope: transfer.Scope,
  dir: String,
  first: Int,
) -> Result(List(Entry), Refusal) {
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.files(scope)
      |> result.map(list.map(_, fn(file) { #(adapter.name, file) }))
      |> result.map_error(fn(reason) {
        Refusal("export_failed", adapter.name <> " files: " <> reason)
      })
    }),
  )
  owned
  |> list.flatten
  |> list.index_map(fn(item, index) { #(first + index, item) })
  |> list.try_map(fn(indexed) {
    let #(index, #(owner, file)) = indexed
    let target = dir <> "/" <> int.to_string(index) <> ".seg"
    let #(name, written) = case file {
      transfer.OnDisk(name, path) -> #(
        name,
        transfer_files.copy_file(path, target, unbounded),
      )
      transfer.Contents(name, bytes) -> #(
        name,
        transfer_files.write_file(target, bytes),
      )
    }
    case written {
      Ok(#(bytes, digest)) ->
        Ok(Entry(File, transfer.Segment(owner, name, 0, [], 0, bytes, digest)))
      Error(reason) ->
        Error(Refusal("export_failed", owner <> "/" <> name <> ": " <> reason))
    }
  })
}

// ---- target ----------------------------------------------------------------

/// Stages `manifest` to activate into `workspace`, refusing what this daemon
/// cannot take before any byte arrives. A repeat with the same manifest and
/// workspace answers the current status. `quarantined` names the extensions
/// built in here that failed to load, whose segments are refused as such.
pub fn stage(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  quarantined: List(String),
  id: String,
  text: String,
  workspace: String,
) -> Result(Status, Refusal) {
  use _ <- result.try(valid_id(id))
  use manifest <- result.try(decode_manifest(text))
  use <- bool.guard(
    manifest.id != id,
    Error(Refusal("invalid_manifest", "the manifest names another transfer")),
  )
  use <- bool.guard(
    !string.starts_with(workspace, "/"),
    Error(Refusal("invalid_request", "workspace must be an absolute path")),
  )
  let intent = digest_text(text <> "\n" <> workspace)
  use prior <- result.try(receipt(ledger, id, Import))
  case prior {
    Some(#(prior_intent, _, _)) if prior_intent == intent ->
      status(ledger, home, id)
    Some(_) ->
      Error(Refusal(
        "transfer_conflict",
        "this transfer id already staged a different manifest or workspace",
      ))
    None -> {
      use _ <- result.try(
        list.try_each(manifest.entries, known(
          columns(ledger),
          adapters,
          quarantined,
          _,
        )),
      )
      use _ <- result.try(absent(ledger, manifest.sessions))
      use _ <- result.try(expire(ledger, home) |> native)
      let bytes = total_bytes(manifest)
      use _ <- result.try(room(ledger, home, bytes))
      let dir = directory(home, id, Import)
      use _ <- result.try(native(transfer_files.remove_tree(dir)))
      use _ <- result.try(native(transfer_files.ensure_dir(dir)))
      let now = albedo_clock.system_ms()
      use _ <- result.try(
        store.writing(ledger, transfers_sql.stage(
          db: _,
          id: id,
          role: role_name(Import),
          intent: intent,
          state: state_name(Staging),
          manifest: text,
          bytes: bytes,
          created_at: now,
          updated_at: now,
          workspace: Some(workspace),
        ))
        |> native,
      )
      status(ledger, home, id)
    }
  }
}

/// The owner and version a segment names must be this daemon's, and its
/// table must have every column the source sent.
fn known(
  columns: fn(String) -> Result(List(String), Refusal),
  adapters: List(Adapter),
  quarantined: List(String),
  entry: Entry,
) -> Result(Nil, Refusal) {
  let segment = entry.segment
  use adapter <- result.try(
    list.find(adapters, fn(adapter) { adapter.name == segment.owner })
    |> result.replace_error(case list.contains(quarantined, segment.owner) {
      True ->
        Refusal(
          "transfer_extension_unavailable",
          "extension "
            <> segment.owner
            <> " is built in here but failed to load, so it can't receive "
            <> segment.name,
        )
      False ->
        Refusal(
          "transfer_unsupported",
          "this daemon has no extension "
            <> segment.owner
            <> " to receive "
            <> segment.name,
        )
    }),
  )
  case entry.kind {
    File -> Ok(Nil)
    Rows -> {
      use table <- result.try(
        list.find(adapter.tables, fn(table) { table.name == segment.name })
        |> result.replace_error(Refusal(
          "transfer_unsupported",
          "extension "
            <> segment.owner
            <> " here does not carry table "
            <> segment.name,
        )),
      )
      use <- bool.guard(
        table.version != segment.version,
        Error(Refusal(
          "transfer_version",
          "extension "
            <> segment.owner
            <> " sends "
            <> segment.name
            <> " version "
            <> int.to_string(segment.version)
            <> "; this daemon knows version "
            <> int.to_string(table.version),
        )),
      )
      use columns <- result.try(columns(segment.name))
      case list.filter(segment.columns, fn(c) { !list.contains(columns, c) }) {
        [] -> Ok(Nil)
        missing ->
          Error(Refusal(
            "transfer_version",
            segment.owner
              <> "/"
              <> segment.name
              <> " here lacks "
              <> string.join(missing, ", "),
          ))
      }
    }
  }
}

fn absent(ledger: store.Store, sessions: List(String)) -> Result(Nil, Refusal) {
  list.try_each(sessions, fn(session) {
    case
      store.reading(ledger, fn(connection) {
        session_rows_sql.exists(db: connection, session:)
      })
    {
      Ok([]) -> Ok(Nil)
      Ok(_) ->
        Error(Refusal(
          "session_exists",
          "session " <> session <> " already lives on this daemon",
        ))
      Error(reason) -> Error(Refusal("storage", reason))
    }
  })
}

/// Free space for the transfer with a margin, and the shared staging quota
/// when other inactive transfers are already staged.
fn room(ledger: store.Store, home: String, bytes: Int) -> Result(Nil, Refusal) {
  use staged <- result.try(
    store.reading(ledger, fn(connection) {
      transfers_sql.room(
        db: connection,
        role: role_name(Import),
        staging: state_name(Staging),
        ready: state_name(Ready),
      )
    })
    |> native,
  )
  let others = int.sum(staged)
  use <- bool.guard(
    staged != [] && others + bytes > staging_quota,
    Error(Refusal(
      "transfer_quota",
      int.to_string(others)
        <> " bytes are already staged for other moves; this one needs "
        <> int.to_string(bytes)
        <> " more, past the "
        <> int.to_string(staging_quota)
        <> " byte limit for moves waiting together",
    )),
  )
  use free <- result.try(native(transfer_files.free_bytes(home)))
  let needed = bytes * 12 / 10 + free_margin
  case free >= needed {
    True -> Ok(Nil)
    False ->
      Error(Refusal(
        "transfer_space",
        "the move needs "
          <> int.to_string(needed)
          <> " free bytes here and "
          <> int.to_string(free)
          <> " are free",
      ))
  }
}

/// Writes one chunk of segment `index` at `offset`; repeating a chunk is fine.
pub fn receive(
  ledger: store.Store,
  home: String,
  id: String,
  index: Int,
  offset: Int,
  bytes: BitArray,
) -> Result(Status, Refusal) {
  use #(state, manifest) <- result.try(staged(ledger, id))
  use <- bool.guard(
    state != Staging,
    Error(Refusal("transfer_state", "the transfer is " <> state_name(state))),
  )
  use entry <- result.try(entry_at(manifest, index))
  use _ <- result.try(
    transfer_files.append_at(
      segment_path(home, id, Import, index, ".part"),
      offset,
      bytes,
      entry.segment.bytes,
    )
    |> result.map_error(fn(error) {
      case error {
        transfer_files.Conflict(reason) -> Refusal("segment_conflict", reason)
        transfer_files.Storage(reason) -> Refusal("storage", reason)
      }
    }),
  )
  status(ledger, home, id)
}

/// Verifies every segment and records the import ready, still inactive.
/// A segment that fails is dropped and named, to be sent again.
pub fn ready(
  ledger: store.Store,
  home: String,
  id: String,
) -> Result(Status, Refusal) {
  use #(state, manifest) <- result.try(staged(ledger, id))
  case state {
    Ready -> status(ledger, home, id)
    Staging -> {
      use _ <- result.try(
        manifest.entries
        |> list.index_map(fn(entry, index) { #(index, entry) })
        |> list.try_each(fn(indexed) { settle(home, id, indexed.0, indexed.1) }),
      )
      use _ <- result.try(
        store.writing(ledger, transfers_sql.change_stage(
          db: _,
          next_state: state_name(Ready),
          updated_at: albedo_clock.system_ms(),
          id: id,
          role: role_name(Import),
          expected_state: state_name(Staging),
        ))
        |> native,
      )
      status(ledger, home, id)
    }
    _ ->
      Error(Refusal("transfer_state", "the transfer is " <> state_name(state)))
  }
}

type VerifyFailure {
  InvalidSegment(String)
  StorageFailure(String)
}

fn settle(
  home: String,
  id: String,
  index: Int,
  entry: Entry,
) -> Result(Nil, Refusal) {
  let final = segment_path(home, id, Import, index, ".seg")
  let part = segment_path(home, id, Import, index, ".part")
  let segment = entry.segment
  let named =
    int.to_string(index) <> " (" <> segment.owner <> "/" <> segment.name <> ")"
  use <- bool.guard(transfer_files.is_regular(final), Ok(Nil))
  // An empty segment has no chunk to send, so nothing created its file.
  use _ <- result.try(
    case segment.bytes == 0 && !transfer_files.is_regular(part) {
      True ->
        transfer_files.write_file(part, <<>>) |> result.replace(Nil) |> native
      False -> Ok(Nil)
    },
  )
  let have = transfer_files.file_size(part)
  use <- bool.guard(
    have != segment.bytes,
    Error(Refusal(
      "segment_incomplete",
      "segment "
        <> named
        <> " has "
        <> int.to_string(have)
        <> " of "
        <> int.to_string(segment.bytes)
        <> " bytes",
    )),
  )
  let checked = case entry.kind {
    Rows -> codec.verify(part, segment) |> result.map_error(InvalidSegment)
    File ->
      case transfer_files.digest(part) {
        Ok(found) if found == segment.digest -> Ok(Nil)
        Ok(_) -> Error(InvalidSegment("digest mismatch"))
        Error(reason) -> Error(StorageFailure(reason))
      }
  }
  case checked {
    Ok(_) -> transfer_files.rename(part, final) |> native
    Error(InvalidSegment(reason)) -> {
      let _removed = transfer_files.remove_tree(part)
      Error(Refusal(
        "segment_invalid",
        "segment " <> named <> ": " <> reason <> "; send it again",
      ))
    }
    Error(StorageFailure(reason)) -> Error(Refusal("storage", reason))
  }
}

/// What the import holds now, and how far activation got.
pub fn status(
  ledger: store.Store,
  home: String,
  id: String,
) -> Result(Status, Refusal) {
  use found <- result.try(imported(ledger, id))
  let entries = found.manifest.entries
  let received =
    list.index_map(entries, fn(entry, index) {
      case
        found.state,
        transfer_files.is_regular(segment_path(home, id, Import, index, ".seg"))
      {
        Staging, False ->
          transfer_files.file_size(segment_path(
            home,
            id,
            Import,
            index,
            ".part",
          ))
        _, _ -> entry.segment.bytes
      }
    })
  Ok(Status(
    found.state,
    received,
    total_bytes(found.manifest),
    found.manifest.root,
    found.activation.lost,
    found.activation.error,
  ))
}

fn staged(
  ledger: store.Store,
  id: String,
) -> Result(#(TransferState, Manifest), Refusal) {
  imported(ledger, id)
  |> result.map(fn(found) { #(found.state, found.manifest) })
}

/// Records what the source delivered after its export; answers how many
/// were new. Each owner maps its own numbers in them to this daemon's.
pub fn record_occurrences(
  ledger: store.Store,
  adapters: List(Adapter),
  id: String,
  occurrences: List(Occurrence),
) -> Result(Int, Refusal) {
  use found <- result.try(imported(ledger, id))
  use <- bool.guard(
    found.state != Active,
    Error(Refusal(
      "transfer_state",
      "the import is "
        <> state_name(found.state)
        <> "; occurrences follow activation",
    )),
  )
  let shift = offset(found.activation)
  let occurrences =
    list.map(occurrences, fn(occurrence) {
      list.fold(adapters, occurrence, fn(occurrence, adapter) {
        adapter.remap(occurrence, shift)
      })
    })
  store.query(ledger, fn(db) {
    use <- store.transaction(db)
    list.try_fold(occurrences, 0, fn(count, occurrence) {
      transfers_sql.record_occurrences(
        db: db,
        kind: transfer.kind_name(occurrence.kind),
        origin: occurrence.origin,
        key: occurrence.key,
        transfer: id,
        detail: occurrence.detail,
      )
      |> result.map(fn(rows) { count + list.length(rows) })
    })
  })
  |> native
}

/// Whether a source recorded this occurrence as delivered before a move.
pub fn occurred(
  ledger: store.Store,
  kind: String,
  origin: String,
  key: String,
) -> Bool {
  case store.reading(ledger, occurrence(_, kind, origin, key)) {
    Ok(Some(_)) -> True
    _ -> False
  }
}

// ---- activation ------------------------------------------------------------
//
// A ready import becomes live in bounded batches, each its own short commit
// among the target's other writes. The imported sessions carry stage
// `importing` from the batch that inserts them until the commit that makes
// them live, and every core reader that lists, opens, admits or delivers to a
// session skips that stage, so nothing sees or runs a partial import. The
// receipt's `activation` records the offsets and the cursor, changed only in
// the transaction that does the work it records.

/// Rows and bytes one batch applies at most.
const batch_rows = 256

const batch_bytes = 1_048_576

type Activation {
  Activation(
    offsets: Option(List(#(String, Int))),
    segment: Int,
    cursor: codec.Cursor,
    lost: List(String),
    error: Option(Refusal),
    /// Sessions to run on another profile here: (session, profile, protocol).
    profiles: List(#(String, String, String)),
    /// The relatives on the source, recorded as the sessions go live.
    family: Family,
  )
}

type Imported {
  Imported(
    state: TransferState,
    manifest: Manifest,
    workspace: String,
    activation: Activation,
  )
}

fn fresh() -> Activation {
  Activation(None, 0, codec.Cursor(0, 0), [], None, [], Family("", "", []))
}

/// Starts or resumes making a ready import live. Answers at once; the work
/// runs in its own process, one per transfer, and `status` follows it.
/// `adopt` is told each session once it is live. `profiles` (session,
/// profile, protocol) are the sessions that go live on another profile than
/// the one they arrived with, and `family` their relatives on the source;
/// only the first activation records them.
pub fn activate(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  profiles: List(#(String, String, String)),
  family: Family,
  adopt: fn(String) -> Nil,
) -> Result(Status, Refusal) {
  use found <- result.try(imported(ledger, id))
  use _ <- result.try(case found.state {
    Ready -> related(found.manifest.sessions, family)
    _ -> Ok(Nil)
  })
  use _ <- result.try(case found.state {
    Staging ->
      Error(Refusal(
        "transfer_state",
        "the transfer is still staging; it activates once ready",
      ))
    Ready ->
      store.writing(ledger, fn(connection) {
        transfers_sql.change_activation(
          db: connection,
          next_state: state_name(Importing),
          activation: Some(encode_activation(
            Activation(..fresh(), profiles:, family:),
          )),
          updated_at: albedo_clock.system_ms(),
          id: id,
          role: role_name(Import),
          expected_state: state_name(Ready),
        )
      })
      |> native
    _ -> Ok(Nil)
  })
  start(ledger, home, adapters, id, adopt)
  status(ledger, home, id)
}

/// Each stub names a session the import carries and a relation family knows.
fn related(sessions: List(String), family: Family) -> Result(Nil, Refusal) {
  list.try_each(family.stubs, fn(stub) {
    case
      list.contains(sessions, stub.session),
      list.contains(["parent", "child", "sibling"], stub.relation)
    {
      True, True -> Ok(Nil)
      False, _ ->
        Error(Refusal(
          "invalid_request",
          "family names session " <> stub.session <> ", which this import lacks",
        ))
      True, False ->
        Error(Refusal(
          "invalid_request",
          "invalid stub relation: " <> stub.relation,
        ))
    }
  })
}

/// After a restart: resumes every activation left mid-way, and removes the
/// staged files of imports that finished.
pub fn resume(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  adopt: fn(String) -> Nil,
) -> Result(Nil, String) {
  use rows <- result.try(
    store.reading(ledger, fn(connection) {
      transfers_sql.resume(
        db: connection,
        role: role_name(Import),
        importing: state_name(Importing),
        installing: state_name(Installing),
        active: state_name(Active),
      )
      |> result.map(
        list.map(_, fn(row) {
          let id = row.id
          let state = row.state
          #(id, parse_state(state))
        }),
      )
    }),
  )
  list.try_each(rows, fn(row) {
    case row.1 {
      Ok(Active) -> transfer_files.remove_tree(directory(home, row.0, Import))
      _ -> Ok(start(ledger, home, adapters, row.0, adopt))
    }
  })
}

fn start(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  adopt: fn(String) -> Nil,
) -> Nil {
  let _started =
    transfer_files.run_once(id, fn() { work(ledger, home, adapters, id, adopt) })
  Nil
}

fn work(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  adopt: fn(String) -> Nil,
) -> Nil {
  let step =
    albedo_protect.attempt(fn() { advance(ledger, home, adapters, id, adopt) })
    |> result.map_error(fn(crash) { Refusal("import_failed", crash) })
    |> result.flatten
  case step {
    Ok(True) -> work(ledger, home, adapters, id, adopt)
    Ok(False) -> Nil
    Error(refusal) -> {
      let _recorded = failed(ledger, id, refusal)
      Nil
    }
  }
}

/// Does the next step of the import; `True` while more remains.
fn advance(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  adopt: fn(String) -> Nil,
) -> Result(Bool, Refusal) {
  use found <- result.try(imported(ledger, id))
  case found.state, found.activation.offsets {
    Importing, None ->
      case prepare(ledger, home, adapters, id, found) {
        Error(Refusal(code, _) as refusal)
          if code == "transfer_collision" || code == "transfer_unsupported"
        -> unready(ledger, id, refusal) |> result.replace(False)
        other -> other |> result.replace(True)
      }
    Importing, Some(_) ->
      transact(ledger, id, Importing, fn(db, found) {
        insert_step(db, home, adapters, id, found)
      })
    Installing, _ -> {
      use more <- result.try(install(ledger, home, adapters, id, found))
      list.each(found.manifest.sessions, adopt)
      Ok(more)
    }
    Active, _ ->
      native(transfer_files.remove_tree(directory(home, id, Import)))
      |> result.replace(False)
    _, _ -> Ok(False)
  }
}

/// Reads every row segment once, before anything is applied: a row whose
/// key this daemon already holds refuses the import, naming its table. Then
/// takes one offset per sequence, the target's highest number so far, and
/// reserves the numbers the import brings above it, so rows other sessions
/// add meanwhile land past them.
fn prepare(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  found: Imported,
) -> Result(Nil, Refusal) {
  let sequences =
    adapters
    |> list.flat_map(fn(adapter) { adapter.shifts })
    |> list.map(fn(shift) { shift.sequence })
    |> list.unique
  use surveyed <- result.try(survey_sequences(
    ledger,
    home,
    adapters,
    id,
    found,
    sequences,
  ))
  let #(highest, tables) = surveyed
  let reserved =
    list.map(tables, fn(table) {
      let #(sequence, sql) = table
      let top =
        highest
        |> list.filter(fn(seen) { seen.0 == sequence })
        |> list.fold(0, fn(top, seen) { int.max(top, seen.1) })
      #(sequence, sql, top)
    })
  use _ <- result.try(list.try_each(reserved, validate_reservation))
  transact(ledger, id, Importing, fn(db, current) {
    case current.activation.offsets {
      Some(_) -> Ok(#(Importing, current.activation))
      None -> {
        use offsets <- result.try(
          list.try_map(reserved, reserve_sequence(db, _)),
        )
        Ok(#(
          Importing,
          Activation(..current.activation, offsets: Some(offsets), error: None),
        ))
      }
    }
  })
  |> result.replace(Nil)
}

fn survey_sequences(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  found: Imported,
  sequences: List(transfer.Sequence),
) -> Result(
  #(List(#(transfer.Sequence, Int)), List(#(transfer.Sequence, List(String)))),
  Refusal,
) {
  store.snapshot(ledger, fn(db) {
    use highest <- result.try(
      found.manifest.entries
      |> list.index_map(fn(entry, index) { #(index, entry) })
      |> list.try_map(fn(indexed) {
        survey(db, home, adapters, id, found, indexed.0, indexed.1)
      }),
    )
    use tables <- result.try(
      list.try_map(sequences, fn(sequence) {
        transfers_sql.prepare(db: db, name: sequence_table(sequence))
        |> result.map(fn(sql) { #(sequence, sql) })
        |> native
      }),
    )
    Ok(#(list.flatten(highest), tables))
  })
}

fn validate_reservation(
  item: #(transfer.Sequence, List(String), Int),
) -> Result(Nil, Refusal) {
  case item {
    #(sequence, [sql], top) if top > 0 ->
      case string.contains(string.uppercase(sql), "AUTOINCREMENT") {
        True -> Ok(Nil)
        False ->
          Error(Refusal(
            "transfer_unsupported",
            sequence_table(sequence)
              <> " numbers rows without AUTOINCREMENT, so imported numbers cannot be reserved",
          ))
      }
    _ -> Ok(Nil)
  }
}

fn reserve_sequence(
  db: sqlight.Connection,
  item: #(transfer.Sequence, List(String), Int),
) -> Result(#(String, Int), String) {
  let #(sequence, sql, top) = item
  case sql {
    [] -> Ok(#(sequence_key(sequence), 0))
    _ -> reserve(db, sequence, top)
  }
}

/// One segment's survey: the highest number of each sequence it holds.
fn survey(
  db: sqlight.Connection,
  home: String,
  adapters: List(Adapter),
  id: String,
  found: Imported,
  index: Int,
  entry: Entry,
) -> Result(List(#(transfer.Sequence, Int)), Refusal) {
  case entry {
    Entry(File, _) -> Ok([])
    Entry(Rows, segment) -> {
      let named = segment.owner <> "/" <> segment.name
      use adapter <- result.try(
        owner(adapters, segment.owner)
        |> result.map_error(Refusal("import_failed", _)),
      )
      use #(maxima, held) <- result.try(
        codec.survey(
          db,
          segment_path(home, id, Import, index, ".seg"),
          segment,
          changes(adapter, segment.name, fn(_) { 0 }, found),
          !list.contains(adapter.shared, segment.name),
        )
        |> result.map_error(fn(reason) {
          Refusal("import_failed", named <> ": " <> reason)
        }),
      )
      use <- bool.guard(
        held,
        Error(Refusal(
          "transfer_collision",
          named
            <> " here already holds a row with the same key as one the move brings; nothing was imported",
        )),
      )
      Ok(
        list.filter_map(maxima, fn(seen) {
          list.find(adapter.shifts, fn(shift) {
            shift.table == segment.name && shift.column == seen.0
          })
          |> result.map(fn(shift) { #(shift.sequence, seen.1) })
        }),
      )
    }
  }
}

/// The offset for `sequence`: the highest number its table has used. Raises
/// the table's AUTOINCREMENT counter past `top` imported numbers.
fn reserve(
  db: sqlight.Connection,
  sequence: transfer.Sequence,
  top: Int,
) -> Result(#(String, Int), String) {
  let table_name = sequence_table(sequence)
  use table <- result.try(identifier.parse(table_name))
  use offset <- result.try(
    transfers_sql.sequence_offset(db:, table:, table_name:)
    |> albedo_sqlite.first(missing: "sequence unavailable"),
  )
  let through = offset + top
  // Check the signed range before either statement can change the counter.
  use <- bool.guard(
    through < -unbounded - 1 || through > unbounded,
    Error("transfer sequence exceeds SQLite's signed integer range"),
  )
  use _ <- result.try(transfers_sql.raise_sequence(
    db:,
    table_name:,
    seq: through,
  ))
  use _ <- result.try(transfers_sql.create_sequence(
    db:,
    table_name:,
    seq: through,
  ))
  Ok(#(sequence_key(sequence), offset))
}

/// Applies one batch of the current row segment, moving to the next segment
/// when it is done, and to installing after the last.
fn insert_step(
  db: sqlight.Connection,
  home: String,
  adapters: List(Adapter),
  id: String,
  found: Imported,
) -> Result(#(TransferState, Activation), String) {
  let activation = Activation(..found.activation, error: None)
  case list.drop(found.manifest.entries, activation.segment) {
    [] ->
      Ok(#(
        Installing,
        Activation(..activation, segment: 0, cursor: codec.Cursor(0, 0)),
      ))
    [Entry(File, _), ..] -> Ok(#(Importing, next(activation, 1)))
    [Entry(Rows, segment), ..] -> {
      use adapter <- result.try(owner(adapters, segment.owner))
      use cursor <- result.try(
        codec.insert(
          db,
          segment_path(home, id, Import, activation.segment, ".seg"),
          segment,
          changes(adapter, segment.name, offset(activation), found),
          list.contains(adapter.shared, segment.name),
          activation.cursor,
          batch_rows,
          batch_bytes,
        )
        |> result.map_error(fn(reason) {
          segment.owner <> "/" <> segment.name <> ": " <> reason
        }),
      )
      use _ <- result.try(case segment.owner, segment.name {
        "core", "sessions" ->
          transfers_sql.insert_step(
            db: db,
            importing: session_info.stage_name(session_info.Importing),
            sessions_json: sessions_json(found),
          )
        _, _ -> Ok(Nil)
      })
      case cursor.rows >= segment.rows {
        True -> Ok(#(Importing, next(activation, 1)))
        False -> Ok(#(Importing, Activation(..activation, cursor: cursor)))
      }
    }
  }
}

/// Runs every owner's install for its staged files, still inert, then makes
/// the sessions live in one commit. An install that fails leaves the import
/// installing, to be repeated; installs repeat nothing they finished.
fn install(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  found: Imported,
) -> Result(Bool, Refusal) {
  let scope = transfer.Scope(home, found.manifest.sessions, found.workspace)
  let origin =
    transfer.Origin(found.manifest.origin, id, found.manifest.workspace)
  let staged = staged_files(home, id, found)
  use lost <- result.try(
    list.try_fold(adapters, [], fn(lost, adapter) {
      case list.key_filter(staged, adapter.name) {
        [] -> Ok(lost)
        files ->
          albedo_protect.guarded(fn() { adapter.install(scope, origin, files) })
          |> result.map(list.append(lost, _))
          |> result.map_error(fn(reason) {
            Refusal("install_failed", adapter.name <> ": " <> reason)
          })
      }
    }),
  )
  transact(ledger, id, Installing, fn(db, current) {
    // A daemon from before the inbox held every input sent its waiting
    // inputs in their old table.
    let unpositioned_mail =
      list.any(current.manifest.entries, fn(entry) {
        entry.kind == Rows
        && entry.segment.owner == "core"
        && entry.segment.name == "mail"
        && !list.contains(entry.segment.columns, "position")
      })
    use _ <- result.try(pending_inputs_inbox.move_imported(
      db,
      current.manifest.sessions,
      unpositioned_mail,
    ))
    // The transcript insert trigger counted every imported row on top of
    // the count the sessions row arrived with.
    use _ <- result.try(transfers_sql.activate_sessions(
      db:,
      idle_stage: session_info.stage_name(session_info.Idle),
      sessions_json: sessions_json(current),
      importing_stage: session_info.stage_name(session_info.Importing),
    ))
    let family = current.activation.family
    use _ <- result.try(
      list.try_each(family.stubs, fn(stub) {
        family_sql.record_stubs(
          db:,
          session: stub.session,
          member: stub.member,
          relation: stub.relation,
          name: stub.name,
          peer: family.origin,
          host: family.host,
        )
      }),
    )
    use _ <- result.try(
      list.try_each(current.activation.profiles, fn(profile) {
        let #(session, name, protocol) = profile
        transfers_sql.install(
          db: db,
          provider: Some(name),
          protocol: protocol,
          id: session,
        )
      }),
    )
    // Each owner settles the rows it imported, such as webhooks filing the
    // letters an older daemon posted unfiled, and names what must be set up
    // again here.
    use notes <- result.try(
      list.try_map(adapters, fn(adapter) {
        albedo_protect.guarded(fn() {
          adapter.activate(
            transfer.Activation(
              found.manifest.sessions,
              inbox.extension_inbox(),
              extension.unscoped(ledger),
            ),
            db,
          )
        })
        |> result.map_error(fn(reason) { adapter.name <> ": " <> reason })
      }),
    )
    Ok(#(
      Active,
      Activation(
        ..current.activation,
        lost: list.unique(list.append(lost, list.flatten(notes))),
        error: None,
      ),
    ))
  })
}

fn staged_files(
  home: String,
  id: String,
  found: Imported,
) -> List(#(String, transfer.Staged)) {
  found.manifest.entries
  |> list.index_map(fn(entry, index) { #(index, entry) })
  |> list.filter_map(fn(indexed) {
    case indexed.1 {
      Entry(File, segment) ->
        Ok(#(
          segment.owner,
          transfer.Staged(
            segment.name,
            segment_path(home, id, Import, indexed.0, ".seg"),
          ),
        ))
      Entry(Rows, _) -> Error(Nil)
    }
  })
}

/// Runs `step` in one write transaction with the receipt read inside it,
/// when the import is still in `state`, and records the state and activation
/// it answers. Another state means someone moved it on: the caller looks
/// again.
fn transact(
  ledger: store.Store,
  id: String,
  state: TransferState,
  step: fn(sqlight.Connection, Imported) ->
    Result(#(TransferState, Activation), String),
) -> Result(Bool, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use found <- result.try(imported_in(db, id))
      case found {
        Some(found) if found.state == state -> {
          use #(next, activation) <- result.try(step(db, found))
          transfers_sql.transact(
            db: db,
            state: state_name(next),
            activation: Some(encode_activation(activation)),
            updated_at: albedo_clock.system_ms(),
            id: id,
            role: role_name(Import),
          )
        }
        _ -> Ok(Nil)
      }
    })
  })
  |> result.replace(True)
  |> result.map_error(Refusal("import_failed", _))
}

/// Records why the import stopped; its state stays, for a retry to resume.
fn failed(
  ledger: store.Store,
  id: String,
  refusal: Refusal,
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use found <- result.try(imported_in(db, id))
      case found {
        Some(found) ->
          transfers_sql.failed(
            db: db,
            activation: Some(encode_activation(
              Activation(..found.activation, error: Some(refusal)),
            )),
            updated_at: albedo_clock.system_ms(),
            id: id,
            role: role_name(Import),
          )
        None -> Ok(Nil)
      }
    })
  })
}

/// A refusal found before anything was applied sends the import back to
/// ready, naming why.
fn unready(
  ledger: store.Store,
  id: String,
  refusal: Refusal,
) -> Result(Nil, Refusal) {
  store.writing(ledger, fn(connection) {
    transfers_sql.change_activation(
      db: connection,
      next_state: state_name(Ready),
      activation: Some(encode_activation(
        Activation(..fresh(), error: Some(refusal)),
      )),
      updated_at: albedo_clock.system_ms(),
      id: id,
      role: role_name(Import),
      expected_state: state_name(Importing),
    )
  })
  |> native
}

/// Applies one whole row segment in `db`, with `offset` for each sequence:
/// what activation does a batch at a time, for an owner's tests.
pub fn apply_segment(
  db: sqlight.Connection,
  adapters: List(Adapter),
  path: String,
  segment: Segment,
  offset: fn(transfer.Sequence) -> Int,
  source: String,
  destination: String,
) -> Result(Nil, String) {
  use adapter <- result.try(owner(adapters, segment.owner))
  let changes = changes_for(adapter, segment.name, offset, source, destination)
  apply_from(
    db,
    path,
    segment,
    changes,
    list.contains(adapter.shared, segment.name),
    codec.Cursor(0, 0),
  )
}

fn apply_from(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: codec.Changes,
  keep: Bool,
  cursor: codec.Cursor,
) -> Result(Nil, String) {
  use <- bool.guard(when: cursor.rows >= segment.rows, return: Ok(Nil))
  use next <- result.try(codec.insert(
    db,
    path,
    segment,
    changes,
    keep,
    cursor,
    batch_rows,
    batch_bytes,
  ))
  apply_from(db, path, segment, changes, keep, next)
}

fn owner(adapters: List(Adapter), name: String) -> Result(Adapter, String) {
  list.find(adapters, fn(adapter) { adapter.name == name })
  |> result.replace_error("this daemon has no extension " <> name)
}

fn changes(
  adapter: Adapter,
  table: String,
  offset: fn(transfer.Sequence) -> Int,
  found: Imported,
) -> codec.Changes {
  changes_for(adapter, table, offset, found.manifest.workspace, found.workspace)
}

/// What `adapter` declares for `table`'s cells, with each sequence's offset.
fn changes_for(
  adapter: Adapter,
  table: String,
  offset: fn(transfer.Sequence) -> Int,
  source: String,
  destination: String,
) -> codec.Changes {
  codec.Changes(
    list.filter_map(adapter.shifts, fn(shift) {
      case shift.table == table {
        True -> Ok(#(shift.column, offset(shift.sequence)))
        False -> Error(Nil)
      }
    }),
    list.filter_map(adapter.rewrites, fn(rewrite) {
      case rewrite.table == table {
        True -> Ok(#(rewrite.column, rewrite.rewrite(_, offset)))
        False -> Error(Nil)
      }
    }),
    list.filter_map(adapter.workspaces, fn(cell) {
      case cell.0 == table {
        True -> Ok(cell.1)
        False -> Error(Nil)
      }
    }),
    source,
    destination,
  )
}

fn offset(activation: Activation) -> fn(transfer.Sequence) -> Int {
  let offsets = option.unwrap(activation.offsets, [])
  fn(sequence) {
    list.key_find(offsets, sequence_key(sequence)) |> result.unwrap(0)
  }
}

fn next(activation: Activation, step: Int) -> Activation {
  Activation(
    ..activation,
    segment: activation.segment + step,
    cursor: codec.Cursor(0, 0),
  )
}

fn sequence_table(sequence: transfer.Sequence) -> String {
  case sequence {
    transfer.Transcript -> "transcript"
    transfer.RowId(table) -> table
  }
}

fn sequence_key(sequence: transfer.Sequence) -> String {
  case sequence {
    transfer.Transcript -> "transcript"
    transfer.RowId(table) -> "rowid:" <> table
  }
}

fn sessions_json(found: Imported) -> String {
  json.array(found.manifest.sessions, json.string) |> json.to_string
}

fn imported(ledger: store.Store, id: String) -> Result(Imported, Refusal) {
  store.reading(ledger, transfers_sql.imported(
    db: _,
    id:,
    role: role_name(Import),
  ))
  |> native
  |> result.try(fn(rows) {
    case rows {
      [] -> Error(not_found())
      [row, ..] ->
        decode_imported(row) |> result.map_error(Refusal("storage", _))
    }
  })
}

fn imported_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(Imported), String) {
  use rows <- result.try(transfers_sql.imported(
    db:,
    id:,
    role: role_name(Import),
  ))
  case rows {
    [] -> Ok(None)
    [row, ..] -> decode_imported(row) |> result.map(Some)
  }
}

fn decode_imported(row: transfers_sql.ImportedRow) -> Result(Imported, String) {
  let transfers_sql.ImportedRow(state, text, workspace, activation) = row
  use state <- result.try(
    parse_state(state)
    |> result.replace_error("the transfer's state is not one this daemon knows"),
  )
  use manifest <- result.try(
    decode_manifest(text) |> result.map_error(fn(refusal) { refusal.detail }),
  )
  use activation <- result.try(case activation {
    None -> Ok(fresh())
    Some(text) ->
      json.parse(text, activation_decoder())
      |> result.replace_error("the transfer's activation record does not parse")
  })
  Ok(Imported(
    state,
    manifest,
    option.unwrap(workspace, manifest.workspace),
    activation,
  ))
}

fn encode_activation(activation: Activation) -> String {
  json.object([
    #(
      "offsets",
      json.nullable(
        activation.offsets,
        json.array(_, fn(offset) {
          json.object([
            #("sequence", json.string(offset.0)),
            #("offset", json.int(offset.1)),
          ])
        }),
      ),
    ),
    #("segment", json.int(activation.segment)),
    #("rows", json.int(activation.cursor.rows)),
    #("bytes", json.int(activation.cursor.bytes)),
    #("lost", json.array(activation.lost, json.string)),
    #(
      "error",
      json.nullable(activation.error, fn(refusal) {
        json.object([
          #("code", json.string(refusal.code)),
          #("detail", json.string(refusal.detail)),
        ])
      }),
    ),
    #(
      "profiles",
      json.array(activation.profiles, fn(profile) {
        json.object([
          #("session", json.string(profile.0)),
          #("profile", json.string(profile.1)),
          #("protocol", json.string(profile.2)),
        ])
      }),
    ),
    #("family", encode_family(activation.family)),
  ])
  |> json.to_string
}

/// The relatives as an activation stores them and a source sends them.
fn encode_family(family: Family) -> json.Json {
  json.object([
    #("origin", json.string(family.origin)),
    #("host", json.string(family.host)),
    #(
      "stubs",
      json.array(family.stubs, fn(stub) {
        json.object([
          #("session_id", json.string(stub.session)),
          #("member", json.string(stub.member)),
          #("relation", json.string(stub.relation)),
          #("name", json.string(stub.name)),
        ])
      }),
    ),
  ])
}

fn family_decoder() -> decode.Decoder(Family) {
  use origin <- decode.field("origin", decode.string)
  use host <- decode.field("host", decode.string)
  use stubs <- decode.field(
    "stubs",
    decode.list({
      use session <- decode.field("session_id", decode.string)
      use member <- decode.field("member", decode.string)
      use relation <- decode.field("relation", decode.string)
      use name <- decode.field("name", decode.string)
      decode.success(Stub(session, member, relation, name))
    }),
  )
  decode.success(Family(origin, host, stubs))
}

fn activation_decoder() -> decode.Decoder(Activation) {
  let offset = {
    use sequence <- decode.field("sequence", decode.string)
    use offset <- decode.field("offset", decode.int)
    decode.success(#(sequence, offset))
  }
  let refusal = {
    use code <- decode.field("code", decode.string)
    use detail <- decode.field("detail", decode.string)
    decode.success(Refusal(code, detail))
  }
  use offsets <- decode.field("offsets", decode.optional(decode.list(offset)))
  use segment <- decode.field("segment", decode.int)
  use rows <- decode.field("rows", decode.int)
  use bytes <- decode.field("bytes", decode.int)
  use lost <- decode.field("lost", decode.list(decode.string))
  use error <- decode.field("error", decode.optional(refusal))
  use profiles <- decode.optional_field(
    "profiles",
    [],
    decode.list({
      use session <- decode.field("session", decode.string)
      use profile <- decode.field("profile", decode.string)
      use protocol <- decode.field("protocol", decode.string)
      decode.success(#(session, profile, protocol))
    }),
  )
  use family <- decode.optional_field(
    "family",
    Family("", "", []),
    family_decoder(),
  )
  decode.success(Activation(
    offsets,
    segment,
    codec.Cursor(rows, bytes),
    lost,
    error,
    profiles,
    family,
  ))
}

/// Removes inactive transfers untouched for seven days, files then receipt.
pub fn expire(ledger: store.Store, home: String) -> Result(Nil, String) {
  let cutoff = albedo_clock.system_ms() - expiry_ms
  use stale <- result.try(
    store.reading(ledger, fn(db) {
      transfers_sql.expired_transfers(
        db:,
        staging_state: state_name(Staging),
        ready_state: state_name(Ready),
        exported_state: state_name(Exported),
        cutoff:,
      )
      |> result.try(
        list.try_map(_, fn(row) {
          parse_role(row.role)
          |> result.replace_error(
            "Decoder failed, expected transfer role, got String in 1",
          )
          |> result.map(fn(role) { #(row.id, role) })
        }),
      )
    }),
  )
  list.try_each(stale, fn(row) {
    use _ <- result.try(
      transfer_files.remove_tree(directory(home, row.0, row.1)),
    )
    store.writing(ledger, transfers_sql.expire(
      db: _,
      id: row.0,
      role: role_name(row.1),
      updated_at: cutoff,
    ))
  })
}

// ---- shared ----------------------------------------------------------------

fn receipt(
  ledger: store.Store,
  id: String,
  role: TransferRole,
) -> Result(Option(#(String, String, String)), Refusal) {
  store.reading(ledger, fn(connection) {
    transfers_sql.receipt(db: connection, id: id, role: role_name(role))
    |> result.map(
      list.map(_, fn(row) {
        let intent = row.intent
        let state = row.state
        let manifest = row.manifest
        #(intent, state, manifest)
      }),
    )
  })
  |> native
  |> albedo_sqlite.optional_first
}

fn entry_at(manifest: Manifest, index: Int) -> Result(Entry, Refusal) {
  case index >= 0 {
    True -> list.drop(manifest.entries, index) |> list.first
    False -> Error(Nil)
  }
  |> result.replace_error(Refusal("segment_not_found", "no such segment"))
}

fn segment_path(
  home: String,
  id: String,
  role: TransferRole,
  index: Int,
  suffix: String,
) -> String {
  directory(home, id, role) <> "/" <> int.to_string(index) <> suffix
}

fn total_bytes(manifest: Manifest) -> Int {
  list.fold(manifest.entries, 0, fn(sum, entry) { sum + entry.segment.bytes })
}

/// Transfer ids are client-chosen; they name a directory, so only a uuid-like
/// spelling is taken.
pub fn valid_id(id: String) -> Result(Nil, Refusal) {
  let ok =
    string.code_unit_size(id) >= 8
    && string.code_unit_size(id) <= 64
    && list.all(string.to_graphemes(id), fn(c) {
      string.contains("0123456789abcdefABCDEF-", c)
    })
  case ok {
    True -> Ok(Nil)
    False -> Error(Refusal("invalid_request", "transfer id must be a uuid"))
  }
}

fn not_found() -> Refusal {
  Refusal("transfer_not_found", "no such transfer here")
}

fn native(result: Result(a, String)) -> Result(a, Refusal) {
  result.map_error(result, Refusal("storage", _))
}

fn digest_text(text: String) -> String {
  text
  |> bit_array.from_string
  |> crypto.hash(crypto.Sha256, _)
  |> bit_array.base16_encode
  |> string.lowercase
}

pub fn encode_manifest(manifest: Manifest) -> String {
  json.object([
    #("protocol", json.int(transfer.protocol)),
    #("id", json.string(manifest.id)),
    #("origin", json.string(manifest.origin)),
    #("root", json.string(manifest.root)),
    #("workspace", json.string(manifest.workspace)),
    #("sessions", json.array(manifest.sessions, json.string)),
    #("watermark", json.int(manifest.watermark)),
    #(
      "segments",
      json.array(manifest.entries, fn(entry) {
        let segment = entry.segment
        json.object([
          #(
            "kind",
            json.string(case entry.kind {
              Rows -> "rows"
              File -> "file"
            }),
          ),
          #("owner", json.string(segment.owner)),
          #("name", json.string(segment.name)),
          #("version", json.int(segment.version)),
          #("columns", json.array(segment.columns, json.string)),
          #("rows", json.int(segment.rows)),
          #("bytes", json.int(segment.bytes)),
          #("digest", json.string(segment.digest)),
        ])
      }),
    ),
  ])
  |> json.to_string
}

pub fn decode_manifest(text: String) -> Result(Manifest, Refusal) {
  let entry = {
    use kind <- decode.field("kind", decode.string)
    use owner <- decode.field("owner", decode.string)
    use name <- decode.field("name", decode.string)
    use version <- decode.field("version", decode.int)
    use columns <- decode.field("columns", decode.list(decode.string))
    use rows <- decode.field("rows", decode.int)
    use bytes <- decode.field("bytes", decode.int)
    use digest <- decode.field("digest", decode.string)
    let segment =
      transfer.Segment(owner, name, version, columns, rows, bytes, digest)
    case kind, bytes >= 0 {
      "rows", True -> decode.success(Entry(Rows, segment))
      "file", True -> decode.success(Entry(File, segment))
      _, _ -> decode.failure(Entry(File, segment), "segment")
    }
  }
  let manifest = {
    use protocol <- decode.field("protocol", decode.int)
    use id <- decode.field("id", decode.string)
    use origin <- decode.field("origin", decode.string)
    use root <- decode.field("root", decode.string)
    use workspace <- decode.field("workspace", decode.string)
    use sessions <- decode.field("sessions", decode.list(decode.string))
    use watermark <- decode.field("watermark", decode.int)
    use entries <- decode.field("segments", decode.list(entry))
    decode.success(#(
      protocol,
      Manifest(id, origin, root, workspace, sessions, watermark, entries),
    ))
  }
  case json.parse(text, manifest) {
    Ok(#(protocol, manifest)) if protocol == transfer.protocol -> Ok(manifest)
    Ok(#(protocol, _)) ->
      Error(Refusal(
        "transfer_protocol",
        "the source speaks transfer protocol "
          <> int.to_string(protocol)
          <> "; this daemon speaks "
          <> int.to_string(transfer.protocol),
      ))
    Error(_) ->
      Error(Refusal("invalid_manifest", "the manifest does not parse"))
  }
}
