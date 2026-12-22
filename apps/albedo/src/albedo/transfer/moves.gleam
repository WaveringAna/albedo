//// Moving a session to another daemon, driven by the source daemon: one
//// `POST /sessions/{id}/move` records the move here and a driver process
//// carries it through `checking`, `exporting`, `copying` and `activating` to
//// `checklist`, where it waits for `finish` to disarm what still acts for the
//// sessions here, mark them moved and make the move `active`. A client that
//// goes away does not stop it, and a daemon restart resumes it from its state
//// (`resume`).
////
//// The driver reaches the target over one ssh connection running
//// `albedo_transfer_relay.py` from the staged bundle, which forwards framed
//// HTTP calls to the target's loopback daemon with that daemon's own token;
//// the token never leaves the target. robot-docs/workspaces.md has the rest.

import albedo/generated/sql/storage/session_rows_sql
import albedo/generated/sql/transfer/moves_sql
import albedo/network/webhook_intake
import albedo/storage/mail
import albedo/transfer/forwarding
import albedo/transfer/relays
import albedo/transfer/transfer_files
import albedo/transfer/transfers.{type Refusal, Refusal}
import albedo/workspace/ssh
import albedo_clock
import albedo_env/log
import albedo_process/registry.{type Registry}
import albedo_sdk/extension
import albedo_sdk/family
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/location
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer.{type Occurrence, Occurrence}
import albedo_sqlite/generated/sql/schema_sql
import albedo_sqlite/schema
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleam/uri

/// Where a move is: checking, exporting, copying and activating are driven
/// here; at the checklist the target is live and finish is waited for.
pub type MoveState {
  Checking
  Exporting
  Copying
  Activating
  Checklist
  Active
  Failed
}

fn move_state_name(state: MoveState) -> String {
  case state {
    Checking -> "checking"
    Exporting -> "exporting"
    Copying -> "copying"
    Activating -> "activating"
    Checklist -> "checklist"
    Active -> "active"
    Failed -> "failed"
  }
}

fn parse_move_state(name: String) -> Result(MoveState, Nil) {
  case name {
    "checking" -> Ok(Checking)
    "exporting" -> Ok(Exporting)
    "copying" -> Ok(Copying)
    "activating" -> Ok(Activating)
    "checklist" -> Ok(Checklist)
    "active" -> Ok(Active)
    "failed" -> Ok(Failed)
    _ -> Error(Nil)
  }
}

/// A move as `GET /transfers/{id}` answers it. `reason` says why a move is
/// waiting (a turn still running, the target out of reach).
pub type Move {
  Move(
    id: String,
    session: String,
    target: String,
    state: MoveState,
    reason: Option(String),
    error: Option(Refusal),
    bytes_done: Int,
    bytes_total: Int,
    target_session: Option(String),
    target_home: Option(String),
    lost: List(String),
    bindings: List(Binding),
    /// The target profile each session mapped here runs on there.
    profiles: List(#(String, String)),
  )
}

/// Something an owner (`transfer.Adapter.bindings`) armed here that would
/// still act for a moved session, which finish disarms. `error` says why a
/// disarm failed.
pub type Binding {
  Binding(
    owner: String,
    found: transfer.Binding,
    status: BindingStatus,
    error: Option(String),
  )
}

pub type BindingStatus {
  Pending
  Disarmed
  DisarmFailed
}

fn binding_status_name(status: BindingStatus) -> String {
  case status {
    Pending -> "pending"
    Disarmed -> "disarmed"
    DisarmFailed -> "failed"
  }
}

fn parse_binding_status(name: String) -> Result(BindingStatus, Nil) {
  case name {
    "pending" -> Ok(Pending)
    "disarmed" -> Ok(Disarmed)
    "failed" -> Ok(DisarmFailed)
    _ -> Error(Nil)
  }
}

/// What a session's representation says once it has moved.
pub type Moved {
  Moved(host: String, workspace: String, transfer_id: String, at: Int)
}

/// Whether a move to `target` could start now, and the daemon found there.
/// `code` is the refusal's code when one says why not.
pub type Preflight {
  Preflight(
    available: Bool,
    reason: Option(String),
    code: Option(String),
    host: String,
    protocol: Option(Int),
    home: Option(String),
    sessions: List(String),
    runs_there: List(RunsThere),
  )
}

/// Whether one session of a move can run on the target: its profile there
/// offering its model, else why not and which other profiles there offer it.
pub type RunsThere {
  RunsThere(
    session: String,
    name: String,
    ok: Bool,
    profile: String,
    model: String,
    reason: Option(String),
    alternatives: List(String),
  )
}

/// The moves ledger, and the `moved` column of `sessions`. A move records the
/// sessions it carries and when their export began (`since`, ms) as it starts
/// exporting, and its bindings from the checklist on.
pub fn initialise(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(moves_sql.create_moves(db: db))
    use _ <- result.try(moves_sql.upgrade_moves(db:))
    moves_sql.add_sessions_moved(db: db)
    |> result.replace(Nil)
  })
}

// ---- records ----------------------------------------------------------------

fn parse_moved(text: String) -> Result(Moved, String) {
  json.parse(text, {
    use host <- decode.field("host", decode.string)
    use workspace <- decode.field("workspace", decode.string)
    use transfer_id <- decode.field("transfer_id", decode.string)
    use at <- decode.field("at", decode.int)
    decode.success(Moved(host, workspace, transfer_id, at))
  })
  |> result.replace_error("the session's moved record does not parse")
}

/// The moved record of a session, or None while it lives here.
pub fn moved(
  ledger: store.Store,
  session: String,
) -> Result(Option(Moved), String) {
  use rows <- result.try(
    store.reading(ledger, fn(connection) {
      moves_sql.moved(db: connection, id: session)
    }),
  )
  case rows {
    [] -> Ok(None)
    [text, ..] -> parse_moved(text) |> result.map(Some)
  }
}

/// The `moved` and `move_pending` fields from already-fetched collection columns.
pub fn moved_fields_from(
  moved_json: Option(String),
  pending: Option(#(String, String)),
) -> List(#(String, json.Json)) {
  let record =
    option.then(moved_json, fn(text) { parse_moved(text) |> option.from_result })
  encode_moved_fields(record, pending)
}

/// The `moved` and `move_pending` fields of a session's representation.
pub fn moved_field(
  ledger: store.Store,
  session: String,
) -> List(#(String, json.Json)) {
  let record = moved(ledger, session) |> result.unwrap(None)
  let pending =
    store.reading(ledger, moves_sql.pending_checklist(
      db: _,
      checklist_state: move_state_name(Checklist),
      session:,
    ))
    |> result.unwrap([])
    |> list.first
    |> option.from_result
    |> option.map(fn(pending) { #(pending.id, pending.target) })
  encode_moved_fields(record, pending)
}

fn encode_moved_fields(
  record: Option(Moved),
  pending: Option(#(String, String)),
) -> List(#(String, json.Json)) {
  [
    #(
      "moved",
      json.nullable(record, fn(record) {
        json.object([
          #("host", json.string(record.host)),
          #("workspace", json.string(record.workspace)),
          #("transfer_id", json.string(record.transfer_id)),
          #("at", json.string(albedo_clock.format_rfc3339(record.at))),
        ])
      }),
    ),
    #(
      "move_pending",
      json.nullable(pending, fn(pending) {
        json.object([
          #("transfer_id", json.string(pending.0)),
          #("host", json.string(relays.target_host(pending.1))),
        ])
      }),
    ),
  ]
}

/// What a moved session answers to new input.
pub fn refusal(record: Moved) -> Refusal {
  Refusal(
    "session_moved",
    "this session moved to "
      <> record.host
      <> " ("
      <> record.workspace
      <> "); continue it there",
  )
}

pub fn read(ledger: store.Store, id: String) -> Result(Move, Refusal) {
  use rows <- result.try(
    store.reading(ledger, fn(db) {
      moves_sql.read_move(db:, id:)
      |> result.try(list.try_map(_, decode_move))
    })
    |> storage,
  )
  case rows {
    [move, ..] -> Ok(move)
    [] -> Error(Refusal("transfer_not_found", "no such move here"))
  }
}

fn decode_move(row: moves_sql.ReadMoveRow) -> Result(Move, String) {
  use state <- result.try(
    parse_move_state(row.state)
    |> result.replace_error(
      "Decoder failed, expected move state, got String in 3",
    ),
  )
  let profiles =
    json.parse(row.profiles, decode.dict(decode.string, decode.string))
    |> result.map(dict.to_list)
    |> result.unwrap([])
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let bindings =
    json.parse(row.bindings, decode.list(binding_decoder()))
    |> result.unwrap([])
  let error = case row.error_code {
    Some(code) -> Some(Refusal(code, option.unwrap(row.error_detail, "")))
    None -> None
  }
  let lost =
    json.parse(row.lost, decode.list(decode.string)) |> result.unwrap([])
  Ok(Move(
    row.id,
    row.session,
    row.target,
    state,
    row.reason,
    error,
    row.bytes_done,
    row.bytes_total,
    row.target_session,
    row.target_home,
    lost,
    bindings,
    profiles,
  ))
}

fn profiles_json(profiles: List(#(String, String))) -> String {
  profiles
  |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) })
  |> json.object
  |> json.to_string
}

fn binding_decoder() -> decode.Decoder(Binding) {
  use owner <- decode.field("owner", decode.string)
  use kind <- decode.field("kind", decode.string)
  use id <- decode.field("id", decode.string)
  use session <- decode.field("session", decode.string)
  use label <- decode.field("label", decode.string)
  use detail <- decode.field("detail", decode.string)
  use old_url <- decode.field("old_url", decode.optional(decode.string))
  use new_url <- decode.field("new_url", decode.optional(decode.string))
  use locate <- decode.field("locate", decode.optional(decode.string))
  use status <- decode.field("status", decode.string)
  let status = parse_binding_status(status) |> result.unwrap(Pending)
  use error <- decode.field("error", decode.optional(decode.string))
  let kind = transfer.parse_kind(kind) |> result.unwrap(transfer.Schedule)
  let found =
    transfer.Binding(kind, id, session, label, detail, old_url, new_url, locate)
  decode.success(Binding(owner, found, status, error))
}

/// A binding as the API shows it; the ledger also keeps its owner, session
/// and route on the target.
fn binding_fields(binding: Binding) -> List(#(String, json.Json)) {
  let found = binding.found
  [
    #("kind", json.string(transfer.kind_name(found.kind))),
    #("id", json.string(found.id)),
    #("label", json.string(found.label)),
    #("detail", json.string(found.detail)),
    #("old_url", json.nullable(found.old_url, json.string)),
    #("new_url", json.nullable(found.new_url, json.string)),
    #("status", json.string(binding_status_name(binding.status))),
    #("error", json.nullable(binding.error, json.string)),
  ]
}

fn stored_bindings(bindings: List(Binding)) -> String {
  json.array(bindings, fn(binding) {
    json.object([
      #("owner", json.string(binding.owner)),
      #("session", json.string(binding.found.session)),
      #("locate", json.nullable(binding.found.locate, json.string)),
      ..binding_fields(binding)
    ])
  })
  |> json.to_string
}

pub fn encode(move: Move) -> json.Json {
  json.object([
    #("id", json.string(move.id)),
    #("session_id", json.string(move.session)),
    #("target", json.string(move.target)),
    #("state", json.string(move_state_name(move.state))),
    #("reason", json.nullable(move.reason, json.string)),
    #(
      "progress",
      json.object([
        #("bytes_done", json.int(move.bytes_done)),
        #("bytes_total", json.int(move.bytes_total)),
      ]),
    ),
    #(
      "error",
      json.nullable(move.error, fn(error) {
        json.object([
          #("code", json.string(error.code)),
          #("detail", json.string(error.detail)),
        ])
      }),
    ),
    #("target_session_id", json.nullable(move.target_session, json.string)),
    #("target_home", json.nullable(move.target_home, json.string)),
    #("lost", json.array(move.lost, json.string)),
    #(
      "bindings",
      json.array(move.bindings, fn(binding) {
        json.object(binding_fields(binding))
      }),
    ),
  ])
}

// ---- starting ---------------------------------------------------------------

/// Records a move of `session` to `target` under `id` and starts its driver.
/// `profiles` maps sessions to the target's profile they run on there. A
/// repeat of the same move answers it as it stands.
pub fn start(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  session: String,
  target: String,
  profiles: List(#(String, String)),
) -> Result(Move, Refusal) {
  use _ <- result.try(transfers.valid_id(id))
  use #(_, path) <- result.try(relays.remote(target))
  let target = location.to_string(path)
  let profiles = list.sort(profiles, fn(a, b) { string.compare(a.0, b.0) })
  let mapping = profiles_json(profiles)
  use prior <- result.try(case read(ledger, id) {
    Ok(move) -> Ok(Some(move))
    Error(Refusal("transfer_not_found", _)) -> Ok(None)
    Error(refusal) -> Error(refusal)
  })
  case prior {
    Some(move)
      if move.session == session
      && move.target == target
      && move.profiles == profiles
    -> {
      launch(home, ledger, adapters, id)
      Ok(move)
    }
    Some(_) ->
      Error(Refusal(
        "transfer_conflict",
        "this transfer id already names another move",
      ))
    None -> {
      use _ <- result.try(case moved(ledger, session) |> storage {
        Ok(Some(record)) -> Error(refusal(record))
        Ok(None) -> Ok(Nil)
        Error(refusal) -> Error(refusal)
      })
      use running <- result.try(
        store.reading(ledger, fn(connection) {
          moves_sql.start_query(
            db: connection,
            session: session,
            active: move_state_name(Active),
            failed: move_state_name(Failed),
          )
        })
        |> storage,
      )
      use <- bool.guard(
        running != [],
        Error(Refusal(
          "move_in_progress",
          "this session is already moving ("
            <> string.join(running, ", ")
            <> ")",
        )),
      )
      use exists <- result.try(
        store.reading(ledger, fn(connection) {
          session_rows_sql.exists(db: connection, session:)
        })
        |> storage,
      )
      use <- bool.guard(
        exists == [],
        Error(Refusal("session_not_found", "session not found")),
      )
      // A session busy now is checked at activation instead.
      use _ <- result.try(check_profile_scope(ledger, session, profiles))
      let now = albedo_clock.system_ms()
      use _ <- result.try(
        store.writing(ledger, moves_sql.insert_move(
          db: _,
          id: Some(id),
          session: session,
          target: target,
          state: move_state_name(Checking),
          profiles: mapping,
          created_at: now,
          updated_at: now,
        ))
        |> storage,
      )
      launch(home, ledger, adapters, id)
      read(ledger, id)
    }
  }
}

fn check_profile_scope(
  ledger: store.Store,
  session: String,
  profiles: List(#(String, String)),
) -> Result(Nil, Refusal) {
  case store.snapshot(ledger, transfers.scope(_, session)) {
    Ok(#(_, _, sessions)) ->
      case list.find(profiles, fn(pair) { !list.contains(sessions, pair.0) }) {
        Ok(#(outside, _)) ->
          Error(Refusal(
            "profile_unavailable",
            outside <> " is not part of this move",
          ))
        Error(_) -> Ok(Nil)
      }
    Error(_) -> Ok(Nil)
  }
}

/// Starts a driver for every move a stopped daemon left unfinished.
pub fn resume(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
) -> Result(Nil, String) {
  use unfinished <- result.try(
    store.reading(ledger, fn(connection) {
      moves_sql.resume(
        db: connection,
        checklist: move_state_name(Checklist),
        active: move_state_name(Active),
        failed: move_state_name(Failed),
      )
    }),
  )
  list.each(unfinished, launch(home, ledger, adapters, _))
  collect_all(ledger)
  Ok(Nil)
}

/// Starts a collector for every target sessions moved to, unless one runs;
/// each stops at once when nothing here is related to what moved there.
pub fn collect_all(ledger: store.Store) -> Nil {
  store.reading(ledger, fn(connection) {
    moves_sql.collect_all(
      db: connection,
      checklist: move_state_name(Checklist),
      active: move_state_name(Active),
    )
  })
  |> result.unwrap([])
  |> list.each(collect(ledger, _))
}

fn launch(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
) -> Nil {
  process.spawn_unlinked(fn() {
    case claim(id) {
      True -> drive_with(home, ledger, adapters, id, relays.connect)
      False -> Nil
    }
  })
  Nil
}

// ---- preflight --------------------------------------------------------------

const preflight_ssh_ms = 5000

/// The relay starts in the host's login shell, which reads the user's
/// profile, on a second ssh session: as much work as the probe, so as long.
/// A relay still starting has not shown the daemon out of reach.
const preflight_relay_open_ms = 5000

/// The target's check reads table columns and lists each profile's models
/// within one first fetch (8 s).
const preflight_check_ms = 10_000

/// Whether `session` could move to `target` now, answered within the 30 s
/// the terminal client waits even when every step is slow: the session's
/// scope at rest, the target's daemon reachable over ssh, and one call
/// there saying its transfer protocol is this daemon's, its schema takes
/// what the export would send, and every session in scope can run there.
pub fn preflight(
  ledger: store.Store,
  home_dir: String,
  adapters: List(transfer.Adapter),
  session: String,
  target: String,
) -> Result(Preflight, Refusal) {
  preflight_with(ledger, home_dir, adapters, session, target, relays.connect)
}

/// `preflight`, reaching the target through `connect`.
pub fn preflight_with(
  ledger: store.Store,
  home_dir: String,
  adapters: List(transfer.Adapter),
  session: String,
  target: String,
  connect: relays.Connector,
) -> Result(Preflight, Refusal) {
  use #(ssh_target, parsed) <- result.try(relays.remote(target))
  let host = relays.host_name(parsed)
  let found = Preflight(False, None, None, host, None, None, [], [])
  use moved <- result.try(moved(ledger, session) |> storage)
  use scope <- result.try(
    case store.snapshot(ledger, transfers.scope(_, session)) {
      Ok(#(_, _, sessions)) -> Ok(Ok(sessions))
      Error(Refusal("session_busy", _) as busy) -> Ok(Error(busy))
      Error(refusal) -> Error(refusal)
    },
  )
  case moved, scope {
    Some(record), _ -> Ok(unavailable(found, relays.Refused(refusal(record))))
    None, Error(busy) -> Ok(unavailable(found, relays.Refused(busy)))
    None, Ok(sessions) -> {
      let found = Preflight(..found, sessions:)
      case
        connect(
          ssh_target,
          host,
          preflight_ssh_ms,
          preflight_relay_open_ms,
          relays.unobserved,
        )
      {
        Error(trouble) -> Ok(unavailable(found, trouble))
        Ok(relay) -> {
          let answer =
            ask_target(ledger, home_dir, adapters, session, relay, found)
          relays.close(relay)
          Ok(answer)
        }
      }
    }
  }
}

/// The preflight once the target answered its one check through `relay`.
fn ask_target(
  ledger: store.Store,
  home_dir: String,
  adapters: List(transfer.Adapter),
  session: String,
  relay: relays.Relay,
  found: Preflight,
) -> Preflight {
  let found = Preflight(..found, home: Some(relay.home))
  case checked(ledger, home_dir, adapters, session, relay, found) {
    Error(trouble) -> unavailable(found, trouble)
    Ok(#(runs, blocking)) ->
      preflight_runs(
        Preflight(..found, protocol: Some(transfer.protocol)),
        runs,
        blocking,
      )
  }
}

/// `found` unavailable for `trouble`, with its code when it is a refusal.
fn unavailable(found: Preflight, trouble: relays.Trouble) -> Preflight {
  let code = case trouble {
    relays.Refused(refusal) -> Some(refusal.code)
    relays.Transport(_) | relays.Flaky(_) -> None
  }
  Preflight(
    ..found,
    available: False,
    reason: Some(relays.describe(trouble)),
    code:,
  )
}

/// `blocking` is why the target would refuse these sessions, if it would.
/// What it can't run yet but takes is only a reason to show.
fn preflight_runs(
  found: Preflight,
  runs: List(RunsThere),
  blocking: Option(String),
) -> Preflight {
  let code = option.map(blocking, fn(_) { "profile_unavailable" })
  Preflight(
    ..found,
    available: blocking == None,
    reason: blocking,
    code:,
    runs_there: runs,
  )
}

/// Why the target would refuse sessions it can't run and has no other
/// profile for. One that takes them (`takes_unfit`) still refuses a session
/// that names no profile, which would run there on whatever profile is
/// active instead of waiting.
fn blocked(
  host: String,
  runs: List(RunsThere),
  takes_unfit: Bool,
) -> Option(String) {
  let #(unnamed, named) = list.partition(runs, fn(run) { run.profile == "" })
  let nameless =
    cannot_run(unnamed)
    |> option.map(string.append(_, ": choose its model with /model first"))
  use <- option.lazy_or(nameless)
  use <- bool.guard(takes_unfit, None)
  use reason <- option.map(cannot_run(named))
  reason
  <> ": sign in there first, or update albedo on "
  <> host
  <> " to move without it"
}

/// The target's `POST /transfers/check`, which writes nothing there: given
/// what this daemon exports for `session` (its rows and its files' owners)
/// and what each session in scope runs on, it answers whether it would
/// stage them, whether each can run there, and whether one that can't moves
/// all the same. Answers what each runs on there and what blocks the move.
fn checked(
  ledger: store.Store,
  home: String,
  adapters: List(transfer.Adapter),
  session: String,
  relay: relays.Relay,
  found: Preflight,
) -> Result(#(List(RunsThere), Option(String)), relays.Trouble) {
  use segments <- result.try(
    transfers.shape(ledger, home, adapters, session)
    |> result.map_error(relays.Refused),
  )
  use wants <- result.try(wanted(ledger, found.sessions, []) |> retried)
  use #(fits, takes_unfit) <- result.try(
    ask(
      relay,
      found.host,
      "POST",
      "/transfers/check",
      transfers.encode_shape(segments, wants),
      preflight_check_ms,
      {
        use fits <- decode.field("sessions", decode.list(fit_decoder()))
        // A daemon from before it took such sessions does not say.
        use takes_unfit <- decode.optional_field(
          "takes_unfit",
          False,
          decode.bool,
        )
        decode.success(#(fits, takes_unfit))
      },
    )
    |> result.map_error(fn(trouble) {
      case trouble {
        relays.Refused(refusal) -> relays.Refused(relays.checked(refusal))
        _ -> trouble
      }
    }),
  )
  let runs = runs_there(ledger, found.host, wants, fits)
  Ok(#(runs, blocked(found.host, runs, takes_unfit)))
}

fn remote_path(target: location.Location) -> String {
  case target {
    location.Remote(_, _, path) -> path
    location.Local(path) -> path
  }
}

/// The reason of the first session that can't run there and has no other
/// profile to run on.
fn cannot_run(runs: List(RunsThere)) -> Option(String) {
  list.find_map(runs, fn(run) {
    case run.ok, run.alternatives, run.reason {
      False, [], Some(reason) -> Ok(reason)
      _, _, _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// One session's fit as a target answers it: (session, ok, problem,
/// alternatives).
fn fit_decoder() -> decode.Decoder(
  #(String, Bool, Option(String), List(String)),
) {
  use session <- decode.field("session_id", decode.string)
  use ok <- decode.field("ok", decode.bool)
  use problem <- decode.field("problem", decode.optional(decode.string))
  use alternatives <- decode.field("alternatives", decode.list(decode.string))
  decode.success(#(session, ok, problem, alternatives))
}

/// Whether each of `wants` can run on `host`, as the target's `fits` say.
fn runs_there(
  ledger: store.Store,
  host: String,
  wants: List(#(String, String, String)),
  fits: List(#(String, Bool, Option(String), List(String))),
) -> List(RunsThere) {
  list.map(wants, fn(want) {
    let #(session, profile, model) = want
    let #(ok, problem, alternatives) =
      list.find_map(fits, fn(found) {
        case found.0 == session {
          True -> Ok(#(found.1, found.2, found.3))
          False -> Error(Nil)
        }
      })
      |> result.unwrap(#(False, Some("no_profile"), []))
    let reason = case ok, problem {
      True, _ -> None
      False, _ if profile == "" -> Some("the session names no provider profile")
      False, Some("no_model") ->
        Some(
          host
          <> "'s "
          <> profile
          <> " profile does not list "
          <> model
          <> " and may refuse it",
        )
      False, _ -> Some(host <> " has no " <> profile <> " profile")
    }
    RunsThere(
      session,
      family.name_of(storage.host(ledger), session),
      ok,
      profile,
      model,
      reason,
      alternatives,
    )
  })
}

/// Each session's (id, profile, model): the profile `profiles` maps it to,
/// else the one its row names. A row from before sessions kept one names
/// none, and the target's own default for it need not be this daemon's.
fn wanted(
  ledger: store.Store,
  sessions: List(String),
  profiles: List(#(String, String)),
) -> Result(List(#(String, String, String)), String) {
  let ids = json.to_string(json.array(sessions, json.string))
  use rows <- result.map(
    store.reading(ledger, moves_sql.wanted(db: _, param: ids)),
  )
  use session <- list.filter_map(sessions)
  use row <- result.map(list.find(rows, fn(row) { row.id == session }))
  let profile = list.key_find(profiles, session) |> result.unwrap(row.provider)
  #(session, profile, row.model)
}

/// One JSON call to a target's transfer routes, refused as another protocol
/// when the answer says the target speaks one (`relays.speaking`).
fn ask(
  relay: relays.Relay,
  host: String,
  method: String,
  path: String,
  body: String,
  timeout_ms: Int,
  decoder: decode.Decoder(a),
) -> Result(a, relays.Trouble) {
  let content_type = case body {
    "" -> ""
    _ -> "application/json"
  }
  use answer <- result.try(relays.call(
    relay,
    method,
    path,
    content_type,
    bit_array.from_string(body),
    timeout_ms,
  ))
  use answer <- result.try(relays.speaking(host, answer))
  relays.answered(answer, decoder)
}

// ---- the driver -------------------------------------------------------------
//
// Each state is a phase the driver resumes from after a dropped connection or
// a restart, and every call it makes there is one the target answers the
// same way when repeated (robot-docs/workspaces.md, "Move phases"):
//
// - checking: waits for the sessions to be idle; no call.
// - exporting: exports here once, stages the manifest there (`PUT import`),
//   then copies as copying does.
// - copying: reads what arrived (`GET import`, staging again if the target
//   lost it) and sends the rest of each segment.
// - activating: one `POST activate` carries the profiles, the relatives here
//   and the protocol; the target verifies, checks each session runs there
//   and makes them live, answering once they are (else the driver polls
//   `GET import`). Its status names the target's intake listener, from which
//   each binding's url there follows.

type Driver {
  Driver(
    home: String,
    ledger: store.Store,
    adapters: List(transfer.Adapter),
    id: String,
    connect: relays.Connector,
  )
}

/// What a step did: moved the state on, or waits (a turn still running).
type Step {
  Next
  Waiting(String)
}

/// Consecutive troubles: transport ones only slow the retries down (a
/// laptop asleep, wifi gone), flaky ones end the move after `flaky_limit`.
type Attempts {
  Attempts(transport: Int, flaky: Int)
}

const settle_ms = 1000

const poll_ms = 500

const flaky_limit = 5

const relay_open_ms = 30_000

/// Drives move `id` until it waits at its checklist or fails, reaching the
/// target through `connect`; `launch` runs it in a process of its own.
pub fn drive_with(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  connect: relays.Connector,
) -> Nil {
  drive(Driver(home, ledger, adapters, id, connect), None, Attempts(0, 0))
}

fn drive(
  driver: Driver,
  relay: Option(relays.Relay),
  attempts: Attempts,
) -> Nil {
  case read(driver.ledger, driver.id) {
    Ok(Move(state: Checking, ..) as move)
    | Ok(Move(state: Exporting, ..) as move)
    | Ok(Move(state: Copying, ..) as move)
    | Ok(Move(state: Activating, ..) as move) -> {
      let stepped = advance_with_relay(driver, move, relay)
      case stepped {
        Ok(#(relay, Next)) -> drive(driver, relay, Attempts(0, 0))
        Ok(#(relay, Waiting(reason))) -> {
          note_if_changed(driver, move, reason)
          albedo_clock.sleep(settle_ms)
          drive(driver, relay, attempts)
        }
        Error(relays.Refused(refusal)) -> {
          let _failed = fail(driver, refusal)
          Nil
        }
        Error(relays.Flaky(why)) if attempts.flaky + 1 >= flaky_limit -> {
          let _failed = fail(driver, Refusal("move_failed", why))
          Nil
        }
        Error(relays.Flaky(why)) -> {
          let _noted = note(driver, Some(why <> "; trying again"))
          albedo_clock.sleep(relays.backoff(attempts.flaky))
          drive(driver, None, Attempts(..attempts, flaky: attempts.flaky + 1))
        }
        Error(relays.Transport(why)) -> {
          let _noted = note(driver, Some(why <> "; trying again"))
          albedo_clock.sleep(relays.backoff(attempts.transport))
          drive(
            driver,
            None,
            Attempts(..attempts, transport: attempts.transport + 1),
          )
        }
      }
    }
    // Finished, failed, or the store gone with the daemon.
    _ ->
      case relay {
        Some(relay) -> relays.close(relay)
        None -> Nil
      }
  }
}

/// One step; checking needs no target, so the relay opens on the first
/// step that does.
fn advance_with_relay(
  driver: Driver,
  move: Move,
  relay: Option(relays.Relay),
) -> Result(#(Option(relays.Relay), Step), relays.Trouble) {
  case move.state, relay {
    Checking, _ -> check_scope(driver, move) |> result.map(pair(relay, _))
    _, Some(relay) -> stepped(driver, move, relay)
    _, None -> {
      use relay <- result.try(reach(driver, move))
      stepped(driver, move, relay)
    }
  }
}

fn pair(
  relay: Option(relays.Relay),
  step: Step,
) -> #(Option(relays.Relay), Step) {
  #(relay, step)
}

fn stepped(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(#(Option(relays.Relay), Step), relays.Trouble) {
  advance(driver, move, relay)
  |> result.map(pair(Some(relay), _))
  |> result.map_error(fn(trouble) {
    relays.close(relay)
    trouble
  })
}

fn note_if_changed(driver: Driver, move: Move, reason: String) -> Nil {
  use <- bool.guard(when: move.reason == Some(reason), return: Nil)
  let _noted = note(driver, Some(reason))
  Nil
}

/// The relay to the move's target. The move's `reason` names each wait on
/// the way. The target's protocol is checked on each answer, not here.
fn reach(driver: Driver, move: Move) -> Result(relays.Relay, relays.Trouble) {
  use #(ssh_target, parsed) <- result.try(
    relays.remote(move.target) |> result.map_error(relays.Refused),
  )
  let host = relays.host_name(parsed)
  let waiting = fn(reason) {
    let _noted = note(driver, Some(reason))
    Nil
  }
  use relay <- result.try(driver.connect(
    ssh_target,
    host,
    ssh.boot_wait_ms,
    relay_open_ms,
    waiting,
  ))
  let _cleared = note(driver, None)
  Ok(relay)
}

/// Records the sessions the move carries and when their export began, once
/// none is mid-turn.
fn check_scope(driver: Driver, move: Move) -> Result(Step, relays.Trouble) {
  case store.snapshot(driver.ledger, transfers.scope(_, move.session)) {
    // From here on what these sessions run is reported to the target at
    // finish (`ran_schedule`, `occurrences`).
    Ok(#(_, _, sessions)) ->
      store.writing(driver.ledger, fn(connection) {
        moves_sql.advance(
          db: connection,
          state: move_state_name(Exporting),
          sessions: json.to_string(json.array(sessions, json.string)),
          since: Some(albedo_clock.system_ms()),
          updated_at: albedo_clock.system_ms(),
          id: driver.id,
        )
      })
      |> retried
      |> result.replace(Next)
    Error(Refusal("session_busy", detail)) -> Ok(Waiting(detail))
    Error(refusal) -> Error(relays.Refused(refusal))
  }
}

fn advance(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Step, relays.Trouble) {
  case move.state {
    Checking -> check_scope(driver, move)
    Exporting ->
      case
        transfers.export(
          driver.ledger,
          driver.home,
          driver.adapters,
          driver.id,
          move.session,
        )
      {
        Error(Refusal("session_busy", detail)) -> {
          use _ <- result.try(set_state(driver, Checking))
          Ok(Waiting(detail))
        }
        Error(refusal) -> Error(relays.Refused(refusal))
        Ok(_) -> {
          use status <- result.try(stage(driver, move, relay))
          use _ <- result.try(
            store.writing(driver.ledger, moves_sql.start_copying(
              db: _,
              state: move_state_name(Copying),
              bytes_total: status.bytes,
              bytes_done: int.sum(status.received),
              updated_at: albedo_clock.system_ms(),
              id: driver.id,
            ))
            |> retried,
          )
          copied(driver, move, relay, status)
        }
      }
    Copying -> {
      use status <- result.try(staged(driver, move, relay))
      copied(driver, move, relay, status)
    }
    Activating | Checklist | Active | Failed -> activate(driver, move, relay)
  }
}

/// Sends what the target lacks of each segment, then moves on to activate.
fn copied(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
  status: Status,
) -> Result(Step, relays.Trouble) {
  use _ <- result.try(copy(driver, move, relay, status))
  set_state(driver, Activating)
}

/// Stages the manifest on the target and answers its status there; a
/// repeat answers what already arrived.
fn stage(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Status, relays.Trouble) {
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id)
    |> result.map_error(relays.Refused),
  )
  use #(_, parsed) <- result.try(
    relays.remote(move.target) |> result.map_error(relays.Refused),
  )
  ask(
    relay,
    relays.host_name(parsed),
    "PUT",
    imports(driver.id)
      <> "?workspace="
      <> uri.percent_encode(remote_path(parsed)),
    manifest,
    relays.call_ms,
    import_status(),
  )
  |> result.map_error(fn(trouble) {
    case trouble {
      relays.Refused(refusal) -> relays.Refused(relays.staged(refusal))
      _ -> trouble
    }
  })
}

/// What the target holds of the import, to resume a copy from; staged
/// again when the target has none.
fn staged(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Status, relays.Trouble) {
  case
    ask(
      relay,
      relays.target_host(move.target),
      "GET",
      imports(driver.id),
      "",
      relays.call_ms,
      import_status(),
    )
  {
    Error(relays.Refused(Refusal("transfer_not_found", _))) ->
      stage(driver, move, relay)
    found -> found
  }
}

/// Sends every segment from where the target's copy ends.
fn copy(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
  status: Status,
) -> Result(Nil, relays.Trouble) {
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id)
    |> result.try(transfers.decode_manifest)
    |> result.map_error(relays.Refused),
  )
  let have = fn(index) {
    list.drop(status.received, index) |> list.first |> result.unwrap(0)
  }
  let host = relays.target_host(move.target)
  manifest.entries
  |> list.index_map(fn(entry, index) { #(index, entry.segment.bytes) })
  |> list.try_fold(int.sum(status.received), fn(done, segment) {
    let #(index, bytes) = segment
    send(driver, relay, host, index, have(index), bytes, done)
  })
  |> result.replace(Nil)
}

/// Sends segment `index` from `offset` to its end, recording progress after
/// each chunk; answers the bytes done overall.
fn send(
  driver: Driver,
  relay: relays.Relay,
  host: String,
  index: Int,
  offset: Int,
  bytes: Int,
  done: Int,
) -> Result(Int, relays.Trouble) {
  use <- bool.guard(offset >= bytes, Ok(done))
  use chunk <- result.try(
    transfers.export_chunk(driver.ledger, driver.home, driver.id, index, offset)
    |> result.map_error(relays.Refused),
  )
  let size = bit_array.byte_size(chunk)
  use <- bool.guard(
    size == 0,
    Error(relays.Flaky(
      "segment " <> int.to_string(index) <> " ended early here",
    )),
  )
  use answer <- result.try(relays.call(
    relay,
    "PUT",
    imports(driver.id)
      <> "/segments/"
      <> int.to_string(index)
      <> "?offset="
      <> int.to_string(offset),
    "application/octet-stream",
    chunk,
    relays.call_ms,
  ))
  use answer <- result.try(relays.speaking(host, answer))
  use _ <- result.try(relays.answered(answer, import_status()))
  let done = done + size
  use _ <- result.try(
    store.writing(driver.ledger, moves_sql.send(
      db: _,
      bytes_done: done,
      updated_at: albedo_clock.system_ms(),
      id: driver.id,
    ))
    |> retried,
  )
  send(driver, relay, host, index, offset + size, bytes, done)
}

/// Asks the target to activate the import (a repeat is harmless), waits for
/// it to go live, then lists what finish will disarm here and waits at the
/// checklist; the sessions here stay live until then. A segment the target
/// found broken sends the move back to copying; a session that can't run
/// there fails it, naming the session.
fn activate(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Step, relays.Trouble) {
  let host = relays.target_host(move.target)
  use sessions <- result.try(sessions(driver.ledger, driver.id) |> retried)
  use wants <- result.try(
    wanted(driver.ledger, sessions, move.profiles) |> retried,
  )
  use family <- result.try(relatives(driver, sessions))
  let request =
    transfers.ActivateRequest(
      transfer.protocol,
      wants,
      move.profiles,
      family,
      unfit: sessions,
    )
  use answer <- result.try(relays.call(
    relay,
    "POST",
    imports(driver.id) <> "/activate",
    "application/json",
    bit_array.from_string(transfers.encode_activate_request(request)),
    relays.call_ms,
  ))
  use answer <- result.try(relays.speaking(host, answer))
  use status <- result.try(case relays.answered(answer, import_status()) {
    // A segment that failed its check was dropped there: send it again.
    Error(relays.Refused(Refusal(code, detail)))
      if code == "segment_invalid" || code == "segment_incomplete"
    -> {
      use _ <- result.try(set_state(driver, Copying))
      Error(relays.Flaky(detail))
    }
    Error(relays.Refused(Refusal("profile_unavailable", detail))) ->
      Error(
        relays.Refused(cannot_run_there(
          driver,
          host,
          wants,
          move.profiles,
          answer,
          detail,
        )),
      )
    found -> found
  })
  use status <- result.try(case status.state {
    transfers.Active -> Ok(status)
    _ -> settled(driver, relay, host)
  })
  use bindings <- result.try(
    armed(driver.ledger, driver.adapters, sessions) |> retried,
  )
  let bindings = list.map(bindings, located(status.intake, _))
  use _ <- result.try(
    store.writing(driver.ledger, fn(connection) {
      moves_sql.activate(
        db: connection,
        state: move_state_name(Checklist),
        target_session: status.session,
        target_home: Some(relay.home),
        lost: json.to_string(json.array(status.lost, json.string)),
        bindings: stored_bindings(bindings),
        updated_at: albedo_clock.system_ms(),
        id: driver.id,
      )
    })
    |> retried,
  )
  // Letters the target's sessions write to their relatives here wait there
  // until this daemon collects them.
  collect(driver.ledger, move.target)
  Ok(Next)
}

/// The refusal of a move whose session can't run on the target, naming the
/// first such session from the fits the target's 422 carries. A session the
/// move switches to another profile comes first: a target that takes the rest
/// as they are refuses only those.
fn cannot_run_there(
  driver: Driver,
  host: String,
  wants: List(#(String, String, String)),
  switched: List(#(String, String)),
  answer: #(Int, BitArray),
  detail: String,
) -> Refusal {
  let fits =
    bit_array.to_string(answer.1)
    |> result.try(fn(text) {
      json.parse(
        text,
        decode.field("sessions", decode.list(fit_decoder()), decode.success),
      )
      |> result.replace_error(Nil)
    })
    |> result.unwrap([])
  let #(first, rest) =
    runs_there(driver.ledger, host, wants, fits)
    |> list.filter(fn(run) { !run.ok })
    |> list.partition(fn(run) {
      result.is_ok(list.key_find(switched, run.session))
    })
  case fits, list.first(list.append(first, rest)) {
    [_, ..], Ok(run) ->
      Refusal(
        "profile_unavailable",
        run.name
          <> " ("
          <> run.session
          <> "): "
          <> option.unwrap(run.reason, "it can't run there"),
      )
    _, _ -> Refusal("profile_unavailable", detail)
  }
}

/// The relatives of the moved sessions that stay here, so "parent" and
/// their names keep resolving on the target.
fn relatives(
  driver: Driver,
  sessions: List(String),
) -> Result(transfers.Family, relays.Trouble) {
  let moved = json.to_string(json.array(sessions, json.string))
  use found <- result.try(
    store.reading(driver.ledger, fn(connection) {
      moves_sql.record_relatives(db: connection, param: moved)
    })
    |> retried,
  )
  use origin <- result.try(transfer_files.identity(driver.home) |> retried)
  let stubs =
    list.map(found, fn(row) {
      transfers.Stub(
        row.session,
        row.member,
        row.relation,
        option.lazy_unwrap(row.name, fn() {
          family.name_of(storage.host(driver.ledger), row.member)
        }),
      )
    })
  Ok(transfers.Family(origin, forwarding.hostname(), stubs))
}

/// Keeps a collect call open to `target` while sessions here are related to
/// sessions moved there.
fn collect(ledger: store.Store, target: String) -> Nil {
  forwarding.collect_from(ledger, target, fn() { related(ledger, target) })
}

/// Whether a session here, not moved itself, is family of a session moved
/// to `target` or wrote to one.
fn related(ledger: store.Store, target: String) -> Bool {
  store.reading(ledger, moves_sql.related_sessions(
    db: _,
    target:,
    checklist_state: move_state_name(Checklist),
    active_state: move_state_name(Active),
  ))
  == Ok([1])
}

/// A binding with its url on the target: its path there on the target's
/// intake listener, when the target has one.
fn located(intake: Option(String), binding: Binding) -> Binding {
  case intake, binding.found.locate {
    Some(origin), Some(path) ->
      Binding(
        ..binding,
        found: transfer.Binding(..binding.found, new_url: Some(origin <> path)),
      )
    _, _ -> binding
  }
}

/// Polls the target's import until it is active.
fn settled(
  driver: Driver,
  relay: relays.Relay,
  host: String,
) -> Result(Status, relays.Trouble) {
  use status <- result.try(ask(
    relay,
    host,
    "GET",
    imports(driver.id),
    "",
    relays.call_ms,
    import_status(),
  ))
  case status.state, status.error {
    transfers.Active, _ -> Ok(status)
    _, Some(error) ->
      Error(relays.Flaky("the target's import stopped: " <> error.detail))
    transfers.Importing, None
    | transfers.Installing, None
    | transfers.Ready, None
    -> {
      albedo_clock.sleep(poll_ms)
      settled(driver, relay, host)
    }
    state, None ->
      Error(
        relays.Refused(Refusal(
          "transfer_state",
          "the target's import is " <> transfers.state_name(state),
        )),
      )
  }
}

/// A target's import as its transfer routes answer it.
type Status {
  Status(
    state: transfers.TransferState,
    bytes: Int,
    received: List(Int),
    session: Option(String),
    lost: List(String),
    error: Option(Refusal),
    /// The origin of the target's intake listener, once the import is live.
    intake: Option(String),
  )
}

fn import_state() -> decode.Decoder(transfers.TransferState) {
  use name <- decode.then(decode.string)
  case transfers.parse_state(name) {
    Ok(state) -> decode.success(state)
    Error(Nil) -> decode.failure(transfers.Staging, "import state")
  }
}

fn import_status() -> decode.Decoder(Status) {
  use state <- decode.field("state", import_state())
  use bytes <- decode.optional_field("bytes", 0, decode.int)
  use received <- decode.optional_field("received", [], decode.list(decode.int))
  use session <- decode.optional_field(
    "session_id",
    None,
    decode.optional(decode.string),
  )
  use lost <- decode.optional_field("lost", [], decode.list(decode.string))
  use error <- decode.optional_field(
    "error",
    None,
    decode.optional({
      use code <- decode.field("code", decode.string)
      use detail <- decode.field("detail", decode.string)
      decode.success(Refusal(code, detail))
    }),
  )
  use intake <- decode.optional_field(
    "intake_url",
    None,
    decode.optional(decode.string),
  )
  decode.success(Status(state, bytes, received, session, lost, error, intake))
}

fn imports(id: String) -> String {
  "/transfers/" <> id <> "/import"
}

fn set_state(driver: Driver, state: MoveState) -> Result(Step, relays.Trouble) {
  store.writing(driver.ledger, moves_sql.set_state(
    db: _,
    state: move_state_name(state),
    updated_at: albedo_clock.system_ms(),
    id: driver.id,
  ))
  |> retried
  |> result.replace(Next)
}

fn note(driver: Driver, reason: Option(String)) -> Result(Nil, String) {
  store.writing(driver.ledger, moves_sql.note(
    db: _,
    reason: reason,
    updated_at: albedo_clock.system_ms(),
    id: driver.id,
  ))
}

fn fail(driver: Driver, refusal: Refusal) -> Result(Nil, String) {
  store.writing(driver.ledger, moves_sql.fail(
    db: _,
    state: move_state_name(Failed),
    error_code: Some(refusal.code),
    error_detail: Some(refusal.detail),
    updated_at: albedo_clock.system_ms(),
    id: driver.id,
  ))
}

/// A ledger write that failed here is tried again, like a dropped target.
fn retried(outcome: Result(a, String)) -> Result(a, relays.Trouble) {
  result.map_error(outcome, fn(reason) { relays.Flaky("storage: " <> reason) })
}

fn storage(outcome: Result(a, String)) -> Result(a, Refusal) {
  result.map_error(outcome, Refusal("storage", _))
}

// ---- the checklist ----------------------------------------------------------
//
// Once the target is live the move waits at `checklist`, the sessions here
// still live, until `finish` disarms what would still act for them here,
// reports what they ran since their export so the target skips it, and marks
// them moved. Anything that reaches a moved session after that is refused
// once with a note in its transcript (`tell_refused`) and then quietly.

/// The sessions a move carries, recorded as it began exporting.
fn sessions(ledger: store.Store, id: String) -> Result(List(String), String) {
  use rows <- result.try(
    store.reading(ledger, fn(connection) {
      moves_sql.sessions(db: connection, id: id)
    }),
  )
  case rows {
    [text, ..] ->
      json.parse(text, decode.list(decode.string))
      |> result.replace_error("the move's sessions do not parse")
    [] -> Error("no such move here")
  }
}

/// What would still act here for `sessions`, as each owner lists it.
fn armed(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  sessions: List(String),
) -> Result(List(Binding), String) {
  use adapters <- result.try(present_adapters(ledger, adapters))
  let context =
    transfer.BindingsContext(
      sessions,
      webhook_intake.url,
      extension.unscoped(ledger),
    )
  list.try_map(adapters, fn(adapter) {
    adapter.bindings(context)
    |> result.map(list.map(_, Binding(adapter.name, _, Pending, None)))
  })
  |> result.map(list.flatten)
}

/// A wholly absent adapter schema may belong to an extension never installed
/// here. Once any declared table exists, its callbacks report storage failures.
fn present_adapters(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
) -> Result(List(transfer.Adapter), String) {
  use tables <- result.map(store.reading(ledger, schema_sql.table_names))
  let names = tables |> list.map(schema.ascii_fold) |> set.from_list
  list.filter(adapters, fn(adapter) {
    adapter.tables == []
    || list.any(adapter.tables, fn(table) {
      set.contains(names, schema.ascii_fold(table.name))
    })
  })
}

const finish_ssh_ms = 10_000

const finish_relay_ms = 10_000

/// Disarms the move's bindings, reports what its sessions ran since their
/// export to the target and marks them moved. A step that fails keeps the
/// move at its checklist with the error, for a repeat to go on from there;
/// a move already active answers as it is.
pub fn finish(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
) -> Result(Move, Refusal) {
  finish_with(ledger, adapters, id, relays.connect)
}

/// `finish`, reaching the target through `connect`.
pub fn finish_with(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  connect: relays.Connector,
) -> Result(Move, Refusal) {
  use move <- result.try(read(ledger, id))
  case move.state {
    Active -> Ok(move)
    Checklist -> {
      let outcome = case finished(ledger, adapters, move, connect) {
        Ok(_) -> Ok(Nil)
        Error(refusal) ->
          store.writing(ledger, moves_sql.finish_with(
            db: _,
            error_code: Some(refusal.code),
            error_detail: Some(refusal.detail),
            updated_at: albedo_clock.system_ms(),
            id: id,
            state: move_state_name(Checklist),
          ))
      }
      use _ <- result.try(outcome |> storage)
      read(ledger, id)
    }
    state ->
      Error(Refusal(
        "transfer_state",
        "the move is "
          <> move_state_name(state)
          <> "; it finishes from its checklist",
      ))
  }
}

fn finished(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  move: Move,
  connect: relays.Connector,
) -> Result(Nil, Refusal) {
  use sessions <- result.try(sessions(ledger, move.id) |> storage)
  // Listed again: anything armed since the checklist was read goes too.
  use now <- result.try(armed(ledger, adapters, sessions) |> storage)
  let listed =
    list.append(
      move.bindings,
      list.filter(now, fn(binding) {
        !list.any(move.bindings, fn(known) {
          known.found.kind == binding.found.kind
          && known.found.id == binding.found.id
        })
      }),
    )
  let bindings = list.map(listed, disarm(ledger, adapters, _))
  use _ <- result.try(
    {
      let encoded_bindings = stored_bindings(bindings)
      let updated_at = albedo_clock.system_ms()
      store.writing(ledger, moves_sql.finished(
        db: _,
        bindings: encoded_bindings,
        updated_at: updated_at,
        id: move.id,
      ))
    }
    |> storage,
  )
  let failed =
    list.filter(bindings, fn(binding) { binding.status == DisarmFailed })
  use <- bool.guard(
    failed != [],
    Error(Refusal(
      "disarm_failed",
      int.to_string(list.length(failed))
        <> " of "
        <> int.to_string(list.length(bindings))
        <> " could not be disarmed; finish again to retry",
    )),
  )
  use _ <- result.try(report(ledger, adapters, move, sessions, connect))
  use moved <- result.map(mark_moved(ledger, move, sessions) |> storage)
  // The live actors of these sessions refuse new input from now on.
  list.each(sessions, fn(session) {
    registry.call_with(watchers(), session, moved, missing: Nil, crashed: Nil)
  })
}

/// Disarms one binding through its owner; one already disarmed stays so.
fn disarm(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  binding: Binding,
) -> Binding {
  let outcome = case binding.status {
    Disarmed -> Ok(Nil)
    _ ->
      case list.find(adapters, fn(adapter) { adapter.name == binding.owner }) {
        Ok(adapter) -> adapter.disarm(extension.unscoped(ledger), binding.found)
        Error(_) -> Error("no extension " <> binding.owner <> " here")
      }
  }
  case outcome {
    Ok(_) -> Binding(..binding, status: Disarmed, error: None)
    Error(reason) ->
      Binding(..binding, status: DisarmFailed, error: Some(reason))
  }
}

/// Tells the target what the sessions ran here after their export, so it
/// skips those; nothing to tell needs no connection.
fn report(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  move: Move,
  sessions: List(String),
  connect: relays.Connector,
) -> Result(Nil, Refusal) {
  use found <- result.try(
    occurrences(ledger, adapters, move.id, sessions) |> storage,
  )
  use <- bool.guard(found == [], Ok(Nil))
  let unreachable = fn(why) {
    Refusal("target_unreachable", why <> "; finish again once it is back")
  }
  use #(ssh_target, parsed) <- result.try(relays.remote(move.target))
  let host = relays.host_name(parsed)
  use relay <- result.try(
    connect(ssh_target, host, finish_ssh_ms, finish_relay_ms, relays.unobserved)
    |> result.map_error(fn(trouble) {
      case trouble {
        relays.Transport(why) | relays.Flaky(why) -> unreachable(why)
        relays.Refused(refusal) -> refusal
      }
    }),
  )
  let body =
    json.object([
      #(
        "occurrences",
        json.array(list.take(found, 10_000), fn(occurrence) {
          json.object([
            #("kind", json.string(transfer.kind_name(occurrence.kind))),
            #("origin", json.string(occurrence.origin)),
            #("key", json.string(occurrence.key)),
            #("detail", json.nullable(occurrence.detail, json.string)),
          ])
        }),
      ),
    ])
    |> json.to_string
  let sent =
    relays.call_json(
      relay,
      "POST",
      imports(move.id) <> "/occurrences",
      body,
      decode.field("recorded", decode.int, decode.success),
    )
  relays.close(relay)
  case sent {
    Ok(_) -> Ok(Nil)
    Error(relays.Refused(refusal)) -> Error(refusal)
    Error(relays.Transport(why)) | Error(relays.Flaky(why)) ->
      Error(unreachable(why))
  }
}

/// What the sessions ran here from their export on: schedules as they fired,
/// event letters, and what each owner reports.
fn occurrences(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  sessions: List(String),
) -> Result(List(Occurrence), String) {
  use cutoff <- result.try(
    store.reading(ledger, moves_sql.occurrence_cutoff(db: _, id:)),
  )
  let since = list.first(cutoff) |> result.unwrap(0)
  use fired <- result.try(
    store.reading(ledger, fn(db) {
      moves_sql.recorded_schedules(
        db:,
        move: id,
        schedule_kind: transfer.kind_name(transfer.Schedule),
      )
      |> result.map(
        list.map(_, fn(row) {
          Occurrence(transfer.schedule, row.origin, row.key, None)
        }),
      )
    }),
  )
  use adapters <- result.try(present_adapters(ledger, adapters))
  let scope = extension.unscoped(ledger)
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.occurrences(scope, sessions, since)
    }),
  )
  let sessions_json = json.to_string(json.array(sessions, json.string))
  use letters <- result.try(
    store.reading(ledger, fn(db) {
      moves_sql.recent_event_letters(db:, since:, sessions_json:)
    }),
  )
  Ok(
    list.flatten([
      fired,
      list.map(letters, Occurrence(transfer.letter, "", _, None)),
      ..owned
    ]),
  )
}

/// Marks every session the move carried moved and the move active; returns
/// the record they now answer with.
fn mark_moved(
  ledger: store.Store,
  move: Move,
  sessions: List(String),
) -> Result(Moved, String) {
  let now = albedo_clock.system_ms()
  let moved = Moved(relays.target_host(move.target), move.target, move.id, now)
  let record =
    json.object([
      #("host", json.string(moved.host)),
      #("workspace", json.string(moved.workspace)),
      #("transfer_id", json.string(moved.transfer_id)),
      #("at", json.int(now)),
    ])
    |> json.to_string
  store.query(ledger, fn(db) {
    use <- store.transaction(db)
    use _ <- result.try(
      list.try_each(sessions, fn(session) {
        moves_sql.mark_moved(db: db, moved: Some(record), id: session)
      }),
    )
    moves_sql.mark_moved_query(
      db: db,
      state: move_state_name(Active),
      updated_at: now,
      id: move.id,
    )
  })
  |> result.replace(moved)
}

/// Called by a session actor as it starts, before it reads `moved`: `tell`
/// hands it the record once a move of it finishes while it is live.
pub fn watch(session: String, tell: fn(Moved) -> Nil) -> Nil {
  registry.register(watchers(), session, tell)
}

pub fn unwatch(session: String) -> Nil {
  registry.forget(watchers(), session)
}

/// The table `albedo_session_moves`, from session id to the closure its live
/// actor registered.
fn watchers() -> Registry(String, fn(Moved) -> Nil) {
  registry.new(atom.create("albedo_session_moves"))
}

/// Calls `path` with the JSON `body` on the daemon `session` moved to,
/// through a relay of its own, and answers what it said; None while the
/// session lives here.
pub fn ask_moved(
  ledger: store.Store,
  session: String,
  path: String,
  body: String,
) -> Result(Option(dynamic.Dynamic), String) {
  use record <- result.try(moved(ledger, session))
  case record {
    None -> Ok(None)
    Some(record) -> {
      use relay <- result.try(
        relays.reach(record.workspace, ssh.boot_wait_ms, relay_open_ms)
        |> result.map_error(relays.describe),
      )
      let answer = relays.call_json(relay, "POST", path, body, decode.dynamic)
      relays.close(relay)
      answer |> result.map(Some) |> result.map_error(relays.describe)
    }
  }
}

/// Records that `session` ran schedule `job` due at `due` (seconds) while a
/// move of it is under way, for finish to report.
pub fn ran_schedule(
  ledger: store.Store,
  session: String,
  job: Int,
  due: Int,
) -> Nil {
  let recorded =
    store.writing(ledger, moves_sql.record_schedule_fire(
      db: _,
      schedule_kind: transfer.kind_name(transfer.Schedule),
      origin: int.to_string(job),
      occurrence_key: int.to_string(due),
      session:,
      exporting_state: move_state_name(Exporting),
      copying_state: move_state_name(Copying),
      activating_state: move_state_name(Activating),
      checklist_state: move_state_name(Checklist),
    ))
  case recorded {
    Ok(_) -> Nil
    Error(reason) -> log.warning("moves: schedule not recorded: " <> reason)
  }
}

/// Something that reached a moved session here: the owner that brought it
/// disarms it, and the session is told the first time.
pub fn refuse(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  arrival: transfer.Arrival,
) -> Nil {
  let first =
    list.find_map(adapters, fn(adapter) {
      case adapter.refuse(extension.unscoped(ledger), arrival) {
        Ok(Some(what)) -> Ok(what)
        _ -> Error(Nil)
      }
    })
  case first {
    Ok(what) -> tell_refused(ledger, arrival.session, what)
    Error(_) -> Nil
  }
}

/// A letter a moved session refused: settled here so it is not offered
/// again. A letter from a session here is forwarded to where it moved; one
/// from another agent that can't be goes back to its sender saying where the
/// session is now; any other goes to `refuse`.
pub fn refuse_letter(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  letter: mail_value.Letter,
  reason: String,
) -> Nil {
  // A letter from a session here goes on to where the recipient moved.
  let forwarded = forwarding.forward(ledger, letter)
  let _recorded = {
    let delivered_at = albedo_clock.system_ms()
    store.writing(ledger, fn(connection) {
      moves_sql.refuse_letter(
        db: connection,
        delivered_at: Some(delivered_at),
        last_error: case forwarded {
          True -> None
          False -> Some(reason)
        },
        id: letter.id,
      )
    })
  }
  case forwarded, letter.kind {
    True, _ -> Nil
    False, mail_value.Task
    | False, mail_value.RequestLetter
    | False, mail_value.Message
    | False, mail_value.Answer(_)
    | False, mail_value.Stopped(..)
    -> bounce(ledger, letter)
    False, _kind ->
      refuse(
        ledger,
        adapters,
        transfer.Arrival(transfer.Letter, letter.id, letter.recipient),
      )
  }
}

/// Writes back to the sender of a refused letter, from the moved session,
/// where to send it instead. Written after the refusal settled, it is the
/// reply an open request waits for. A sender that moved too is not written
/// to, so two moved sessions do not bounce letters between them.
fn bounce(ledger: store.Store, letter: mail_value.Letter) -> Nil {
  case letter.sender, moved(ledger, letter.recipient) {
    Some(sender), Ok(Some(record)) ->
      case moved(ledger, sender) {
        Ok(None) -> write_back(ledger, letter, sender, record)
        _ -> Nil
      }
    _, _ -> Nil
  }
}

fn write_back(
  ledger: store.Store,
  letter: mail_value.Letter,
  sender: String,
  record: Moved,
) -> Nil {
  let name = family.name_of(storage.host(ledger), letter.recipient)
  let body =
    "not delivered: "
    <> name
    <> " moved to "
    <> record.host
    <> " ("
    <> letter.recipient
    <> "); resend there"
  let from = Some(letter.recipient)
  case
    mail.post(
      ledger,
      mail.new_id(),
      sender,
      from,
      name,
      mail_value.Message,
      body,
    )
  {
    Ok(_) -> Nil
    Error(reason) ->
      log.warning(
        "moves: refused letter not answered to " <> sender <> ": " <> reason,
      )
  }
}

/// Leaves a note in a moved session's transcript that `what` reached it here
/// and did not run.
pub fn tell_refused(ledger: store.Store, session: String, what: String) -> Nil {
  case moved(ledger, session) {
    Ok(Some(record)) -> {
      let text =
        what
        <> " arrived after this session moved to "
        <> record.host
        <> " ("
        <> record.workspace
        <> "). It did not run here, and this daemon refuses it from now on; the session goes on there."
      // The session runs nothing here any more: the note is attached to its
      // transcript at once, for whoever reads it.
      case
        mail.post_input(
          ledger,
          input.Input(
            ..input.note(session, "moved", text, text),
            delivery: mail_value.Attach,
          ),
        )
      {
        Ok(_) -> Nil
        Error(refused) ->
          log.warning(
            "moves: note for "
            <> session
            <> " not recorded: "
            <> input.refused_text(refused),
          )
      }
    }
    _ -> Nil
  }
}

/// True for the first live process to claim a move. It holds the claim until
/// it exits.
fn claim(id: String) -> Bool {
  register_name(AlbedoMove(id), process.self())
  == atom.to_dynamic(atom.create("yes"))
}

/// A move's global claim, `{albedo_move, Id}`.
type MoveClaim {
  AlbedoMove(id: String)
}

/// `global` has no Gleam library. This answers `yes` or `no`.
@external(erlang, "global", "register_name")
fn register_name(name: MoveClaim, pid: process.Pid) -> dynamic.Dynamic
