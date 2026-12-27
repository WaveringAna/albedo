//// Durable admissions. A waiting input is an inbox row (`mail`) whose id is
//// also its receipt's; the two share a transaction. Receipts deliberately
//// have no session foreign key and survive deletion.

import albedo/generated/sql/records/storage/operations_sql
import albedo/generated/sql/records/storage/sessions/session_rows_sql
import albedo/platform/refusal.{type Refusal}
import albedo_bytes/term_codec
import albedo_clock
import albedo_sdk/http_api
import albedo_sdk/store
import albedo_sqlite
import albedo_sqlite/generated/sql/schema_sql
import albedo_web/etag
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Loads this module, whose code names the constructors a submission's attached
/// files hold: loading it creates their atoms, which a safe `binary_to_term` of
/// a persisted term needs (robot-docs/migrations.md, "Persisted terms"). A
/// decoder calls it before decoding, so a rename breaks the build instead of
/// the decode.
pub fn preload() -> Nil {
  Nil
}

/// Hash the canonical submitted descriptor, preserving retained fingerprints.
/// It is the same quoted SHA-256 that `etag.strong` produces.
pub fn fingerprint(encoded: String) -> String {
  etag.strong(encoded)
}

/// Canonical message descriptor shared by direct inputs and child creation.
pub fn message_intent(
  text: String,
  pastes: List(String),
  images: List(json.Json),
) -> json.Json {
  json.object([
    #("kind", json.string("message")),
    #("text", json.string(text)),
    #("pastes", json.array(pastes, json.string)),
    #("images", json.preprocessed_array(images)),
  ])
}

pub const retention_ms = 604_800_000

/// What an operation asks of its target.
pub type Kind {
  Create
  Message
  Continue
  Skill
  Command
  AcpPrompt
  /// A kind an older release recorded, kept so its receipt still reads.
  Recorded(String)
}

/// The spelling of `kind` in storage and on the wire.
pub fn kind_name(kind: Kind) -> String {
  case kind {
    Create -> "create"
    Message -> "message"
    Continue -> "continue"
    Skill -> "skill"
    Command -> "command"
    AcpPrompt -> "acp_prompt"
    Recorded(name) -> name
  }
}

fn parse_kind(name: String) -> Kind {
  case name {
    "create" -> Create
    // Messages were recorded as "user" before inputs had kinds of their own.
    "message" | "user" -> Message
    "continue" -> Continue
    "skill" -> Skill
    "command" -> Command
    "acp_prompt" -> AcpPrompt
    other -> Recorded(other)
  }
}

/// Whether the daemon took the operation.
pub type Status {
  Accepted
  Rejected
}

pub fn status_name(status: Status) -> String {
  case status {
    Accepted -> "accepted"
    Rejected -> "rejected"
  }
}

fn parse_status(name: String) -> Result(Status, String) {
  case name {
    "accepted" -> Ok(Accepted)
    "rejected" -> Ok(Rejected)
    _ -> Error("invalid stored operation status")
  }
}

/// Where an accepted input stands: waiting in the inbox, taken by a turn, or
/// cancelled before one took it.
pub type Delivery {
  Awaiting
  Committed
  Cancelled
}

pub fn delivery_name(delivery: Delivery) -> String {
  case delivery {
    Awaiting -> "pending"
    Committed -> "committed"
    Cancelled -> "cancelled"
  }
}

fn parse_delivery(name: String) -> Result(Delivery, String) {
  case name {
    "pending" -> Ok(Awaiting)
    "committed" -> Ok(Committed)
    "cancelled" -> Ok(Cancelled)
    _ -> Error("invalid stored operation delivery")
  }
}

/// How a turn that took inputs stands.
pub type TurnState {
  Running
  Completed
  Interrupted
  Failed
  Abandoned
}

pub fn turn_state_name(state: TurnState) -> String {
  case state {
    Running -> "running"
    Completed -> "completed"
    Interrupted -> "interrupted"
    Failed -> "failed"
    Abandoned -> "abandoned"
  }
}

fn parse_turn_state(name: String) -> Result(TurnState, String) {
  case name {
    "running" -> Ok(Running)
    "completed" -> Ok(Completed)
    "interrupted" -> Ok(Interrupted)
    "failed" -> Ok(Failed)
    "abandoned" -> Ok(Abandoned)
    _ -> Error("invalid stored turn state")
  }
}

pub type Request {
  Request(
    id: String,
    fingerprint: String,
    kind: Kind,
    target: String,
    client_id: Option(String),
  )
}

pub type Receipt {
  Receipt(
    operation: Request,
    status: Status,
    http_status: Int,
    response: String,
    created_at: Int,
    delivery: Option(Delivery),
    blocking_reason: Option(String),
    committed_seq: Option(Int),
    rejection: Option(Rejection),
  )
}

pub type Rejection {
  Rejection(status: Int, code: String, detail: String)
}

pub type Pending {
  Pending(
    id: String,
    session: String,
    payload: BitArray,
    accepted_at: Int,
    acceptance_order: Int,
    kind: Kind,
    blocking_reason: Option(String),
    client_id: Option(String),
  )
}

pub type TurnOutcome {
  TurnOutcome(
    id: String,
    state: TurnState,
    started_at: Int,
    ended_at: Option(Int),
    outcome: Option(#(String, String)),
  )
}

pub type InputOutcome {
  InputOutcome(
    receipt: Receipt,
    acceptance_order: Int,
    turn: Option(TurnOutcome),
  )
}

/// These facts share the transcript connection and remain independent of
/// session rows, so deleting a session does not erase retained input decisions.
pub fn initialise(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(operations_sql.upgrade_operations(db: db))
  use _ <- result.try(operations_sql.upgrade_continuation_markers(db: db))
  use _ <- result.try(scope_display_metadata(db))
  use _ <- result.try(operations_sql.create_input_turns(db:))
  use _ <- result.try(operations_sql.upgrade_input_turns(db:))
  // Pending rows retained their original admission ordering before protocol 3.
  use _ <- result.try(operations_sql.backfill_acceptance_order(db:))
  operations_sql.backfill_session_input_order(db:)
}

// Forks retain the original immutable input identity in their own historical
// metadata. Receipt and pending-input admission identity remains global.
fn scope_display_metadata(db: sqlight.Connection) -> Result(Nil, String) {
  store.transaction(db, fn() {
    list.try_each(
      [
        #("submission_events", operations_sql.scope_submission_events),
        #("continuation_markers", operations_sql.scope_continuation_markers),
      ],
      fn(metadata) { scope_table_metadata(db, metadata.0, metadata.1) },
    )
  })
}

fn scope_table_metadata(
  db: sqlight.Connection,
  table_name: String,
  rebuild: fn(sqlight.Connection) -> Result(Nil, String),
) -> Result(Nil, String) {
  use indexes <- result.try(schema_sql.indexes(db:, name: table_name))
  use global <- result.try(
    list.try_fold(indexes, False, fn(found, index) {
      case found || index.is_unique != 1 {
        True -> Ok(found)
        False -> {
          use columns <- result.map(schema_sql.index_columns(
            db:,
            name: index.name,
          ))
          case columns {
            [column] -> column.name == Some("operation_id")
            _ -> False
          }
        }
      }
    }),
  )
  case global {
    False -> Ok(Nil)
    True -> rebuild(db)
  }
}

pub fn input_outcome(
  ledger: store.Store,
  id: String,
) -> Result(Option(InputOutcome), String) {
  store.snapshot(ledger, fn(db) {
    use receipt <- result.try(lookup_in(db, id))
    case receipt {
      None -> Ok(None)
      Some(receipt) -> {
        use order <- result.try(
          operations_sql.acceptance_order(db:, id:)
          |> albedo_sqlite.first(missing: "input decision disappeared"),
        )
        use rows <- result.try(operations_sql.turn_outcome(db:, id:))
        use turns <- result.try(list.try_map(rows, decode_turn_outcome))
        Ok(
          Some(InputOutcome(
            receipt,
            order,
            list.first(turns) |> option.from_result,
          )),
        )
      }
    }
  })
}

fn decode_turn_outcome(
  row: operations_sql.TurnOutcomeRow,
) -> Result(TurnOutcome, String) {
  use state <- result.map(parse_turn_state(row.state))
  let outcome = case row.outcome_code, row.outcome_detail {
    Some(code), Some(detail) -> Some(#(code, detail))
    _, _ -> None
  }
  TurnOutcome(row.id, state, row.started_at, row.ended_at, outcome)
}

/// Original upload metadata; the transcript and image store own its content.
pub type ImageMetadata {
  ImageMetadata(mime_type: String, width: Int, height: Int, bytes: Int)
}

/// An attached file as people see it: never its saved path or bytes.
pub type FileMetadata {
  FileMetadata(name: String, bytes: Int)
}

pub type DisplaySource {
  DisplayChat
  DisplayJob
  DisplayMail
  DisplayWebhook
  DisplayEvent
  DisplayNote(origin: String)
  DisplayShell
  DisplayContinue
  DisplayAcp
}

pub fn display_source_name(source: DisplaySource) -> String {
  case source {
    DisplayChat -> "chat"
    DisplayJob -> "job"
    DisplayMail -> "mail"
    DisplayWebhook -> "webhook"
    DisplayEvent -> "event"
    DisplayNote(origin) -> origin
    DisplayShell -> "shell"
    DisplayContinue -> "continue"
    DisplayAcp -> "acp"
  }
}

fn display_source(text: String) -> DisplaySource {
  case text {
    "chat" -> DisplayChat
    "job" -> DisplayJob
    "mail" -> DisplayMail
    "webhook" -> DisplayWebhook
    "event" -> DisplayEvent
    "shell" -> DisplayShell
    "continue" -> DisplayContinue
    "acp" -> DisplayAcp
    origin -> DisplayNote(origin)
  }
}

pub type Display {
  Display(
    text: String,
    source: DisplaySource,
    client_id: String,
    operation_id: Option(String),
    images: List(ImageMetadata),
    title_text: Option(String),
    files: List(FileMetadata),
  )
}

/// The submitter's own text. ACP resources can add model-only content and
/// older editor displays cannot separate it from what the person typed.
pub fn human_text(
  operation: Option(String),
  source: DisplaySource,
  original: Option(String),
) -> Option(String) {
  let text = case operation, source, original {
    Some(_), DisplayChat, Some(text) | Some(_), DisplayAcp, Some(text) ->
      Some(text)
    _, _, _ -> None
  }
  option.then(text, fn(value) {
    case string.trim(value) {
      "" -> None
      _ -> Some(value)
    }
  })
}

/// The transcript offset is absent for continuations, which append no row.
pub type Commit {
  Commit(id: String, offset: Option(Int), display: Display)
}

fn encode_display(display: Display) -> BitArray {
  term_codec.encode(#(
    atom.create("display"),
    display.text,
    display_source_name(display.source),
    display.client_id,
    display.operation_id,
    display.images,
    display.title_text,
    display.files,
  ))
}

/// Decode a stored display, crashing on one that is not a display. Displays
/// saved before messages held several images carry an option. Those saved
/// before title text or attached files lack the field.
///
/// A safe decode refuses an atom nobody created yet. This module constructs
/// every record tag a display holds, so the tags exist once it is loaded.
pub fn decode_display(payload: BitArray) -> Display {
  case try_decode_display(payload) {
    Ok(display) -> display
    Error(Nil) -> {
      // nolint: avoid_panic -- Public Display decoder preserves non-Result crash contract for callers across subsystems; rows are written by encode_display.
      panic as "invalid stored display"
    }
  }
}

fn try_decode_display(payload: BitArray) -> Result(Display, Nil) {
  use decoded <- result.try(term_codec.decode_safe(payload))
  decode.run(decoded, saved_display()) |> result.replace_error(Nil)
}

fn saved_display() -> decode.Decoder(Display) {
  use tag <- decode.field(0, atom.decoder())
  use text <- decode.field(1, decode.string)
  use source <- decode.field(2, decode.string)
  use client_id <- decode.field(3, decode.string)
  use operation_id <- decode.field(4, saved_option(decode.string))
  use images <- decode.field(5, saved_images())
  use title_text <- decode.optional_field(6, None, saved_option(decode.string))
  use files <- decode.optional_field(7, [], decode.list(saved_file()))
  let display =
    Display(
      text,
      display_source(source),
      client_id,
      operation_id,
      images,
      title_text,
      files,
    )
  case tag == atom.create("display") {
    True -> decode.success(display)
    False -> decode.failure(display, "Display")
  }
}

/// One image as a list, from before messages held several, or the list.
fn saved_images() -> decode.Decoder(List(ImageMetadata)) {
  decode.one_of(decode.list(saved_image()), [
    saved_option(saved_image())
    |> decode.map(fn(image) { option.values([image]) }),
  ])
}

fn saved_image() -> decode.Decoder(ImageMetadata) {
  use tag <- decode.field(0, atom.decoder())
  use mime_type <- decode.field(1, decode.string)
  use width <- decode.field(2, decode.int)
  use height <- decode.field(3, decode.int)
  use bytes <- decode.field(4, decode.int)
  let image = ImageMetadata(mime_type, width, height, bytes)
  case tag == atom.create("image_metadata") {
    True -> decode.success(image)
    False -> decode.failure(image, "ImageMetadata")
  }
}

fn saved_file() -> decode.Decoder(FileMetadata) {
  use tag <- decode.field(0, atom.decoder())
  use name <- decode.field(1, decode.string)
  use bytes <- decode.field(2, decode.int)
  let file = FileMetadata(name, bytes)
  case tag == atom.create("file_metadata") {
    True -> decode.success(file)
    False -> decode.failure(file, "FileMetadata")
  }
}

/// An `Option` as Erlang stores it: `none` or `{some, Value}`.
fn saved_option(inner: decode.Decoder(a)) -> decode.Decoder(Option(a)) {
  let none = {
    use value <- decode.then(atom.decoder())
    case value == atom.create("none") {
      True -> decode.success(None)
      False -> decode.failure(None, "None")
    }
  }
  let some = {
    use tag <- decode.field(0, atom.decoder())
    use value <- decode.field(1, inner)
    case tag == atom.create("some") {
      True -> decode.success(Some(value))
      False -> decode.failure(Some(value), "Some")
    }
  }
  decode.one_of(none, [some])
}

fn receipt(row: operations_sql.LookupReceiptRow) -> Result(Receipt, String) {
  use status <- result.try(parse_status(row.status))
  use delivery <- result.map(case row.delivery {
    None -> Ok(None)
    Some(name) -> parse_delivery(name) |> result.map(Some)
  })
  Receipt(
    Request(
      row.id,
      row.fingerprint,
      parse_kind(row.kind),
      row.target,
      row.client_id,
    ),
    status,
    row.http_status,
    row.response,
    row.created_at,
    delivery,
    row.blocking_reason,
    row.committed_seq,
    case row.rejection_code, row.rejection_detail {
      Some(code), Some(detail) -> Some(Rejection(row.http_status, code, detail))
      _, _ -> None
    },
  )
}

pub fn lookup(
  ledger: store.Store,
  id: String,
) -> Result(Option(Receipt), String) {
  store.snapshot(ledger, lookup_in(_, id))
}

fn lookup_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(Receipt), String) {
  use rows <- result.try(operations_sql.lookup_receipt(db:, id:))
  use receipts <- result.map(list.try_map(rows, receipt))
  list.first(receipts) |> option.from_result
}

/// Existing receipts win over all mutable validation and UUID age checks.
pub fn check(
  ledger: store.Store,
  request: Request,
) -> Result(Option(Receipt), Refusal) {
  store.snapshot(ledger, check_in(_, request))
}

pub fn check_in(
  db: sqlight.Connection,
  request: Request,
) -> Result(Option(Receipt), Refusal) {
  use receipt <- result.try(refusal.storage(lookup_in(db, request.id)))
  case receipt {
    Some(receipt) -> {
      let original = receipt.operation
      let matches =
        original.id == request.id
        && original.fingerprint == request.fingerprint
        && original.kind == request.kind
        && original.target == request.target
      case matches {
        True -> Ok(Some(receipt))
        False -> Error(refusal.IdConflict)
      }
    }
    None ->
      validate_id(request.id, albedo_clock.system_ms()) |> result.replace(None)
  }
}

/// Admission on the caller's transaction connection. A child and its first
/// input use this boundary so neither can commit without the other.
pub fn admit_in(
  db: sqlight.Connection,
  request: Request,
  http_status: Int,
  response: String,
  delivery: Option(Delivery),
  mutate: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(Receipt, Refusal) {
  use previous <- result.try(check_in(db, request))
  case previous {
    Some(receipt) -> Ok(receipt)
    None -> {
      let now = albedo_clock.system_ms()
      use _ <- result.try(
        insert(db, request, Accepted, http_status, response, now, delivery)
        |> refusal.storage,
      )
      use _ <- result.try(mutate(db))
      Ok(Receipt(
        request,
        Accepted,
        http_status,
        response,
        now,
        delivery,
        None,
        None,
        None,
      ))
    }
  }
}

/// Queues the admission and returns at once; `delivered` gets the receipt in
/// the store's writer once it is committed.
pub fn admit_pending_then(
  ledger: store.Store,
  request: Request,
  queue: fn(sqlight.Connection) -> Result(Nil, Refusal),
  http_status: Int,
  response: String,
  delivered: fn(Result(Receipt, Refusal)) -> Nil,
) -> Nil {
  store.query_then(
    ledger,
    fn(db) {
      store.transaction_with(db, refusal.Unavailable, fn() {
        admit_pending_in(db, request, queue, http_status, response)
      })
    },
    delivered,
  )
}

/// `queue` stores the input in the session's inbox under the request's id
/// (`inbox.insert`), after its acceptance order is taken.
pub fn admit_pending_in(
  db: sqlight.Connection,
  request: Request,
  queue: fn(sqlight.Connection) -> Result(Nil, Refusal),
  http_status: Int,
  response: String,
) -> Result(Receipt, Refusal) {
  admit_in(db, request, http_status, response, Some(Awaiting), fn(db) {
    use available <- result.try(
      session_rows_sql.availability(db:, session: request.target)
      |> albedo_sqlite.first(missing: "session not found")
      |> refusal.storage,
    )
    use _ <- result.try(case available {
      1 -> Ok(Nil)
      _ -> Error(refusal.DeletionInProgress)
    })
    use rows <- result.try(
      operations_sql.advance_input_order(db:, session: request.target)
      |> refusal.storage,
    )
    use order <- result.try(
      list.first(rows)
      |> result.replace_error("session not found")
      |> refusal.storage,
    )
    use _ <- result.try(
      operations_sql.save_acceptance_order(
        db:,
        acceptance_order: Some(order),
        id: request.id,
      )
      |> refusal.storage,
    )
    queue(db)
  })
}

pub fn reject(
  ledger: store.Store,
  request: Request,
  rejection: Rejection,
) -> Result(Receipt, Refusal) {
  store.query(ledger, reject_in(_, request, rejection))
}

/// `reject` without waiting; `delivered` gets the receipt in the store's
/// writer once it is committed.
pub fn reject_then(
  ledger: store.Store,
  request: Request,
  rejection: Rejection,
  delivered: fn(Result(Receipt, Refusal)) -> Nil,
) -> Nil {
  store.query_then(ledger, reject_in(_, request, rejection), delivered)
}

fn reject_in(
  db: sqlight.Connection,
  request: Request,
  rejection: Rejection,
) -> Result(Receipt, Refusal) {
  store.transaction_with(db, refusal.Unavailable, fn() {
    use previous <- result.try(check_in(db, request))
    case previous {
      Some(receipt) -> Ok(receipt)
      None -> {
        let now = albedo_clock.system_ms()
        use _ <- result.try(
          insert(db, request, Rejected, rejection.status, "", now, None)
          |> refusal.storage,
        )
        use _ <- result.try(
          operations_sql.save_rejection(
            db:,
            rejection_code: Some(rejection.code),
            rejection_detail: Some(rejection.detail),
            id: request.id,
          )
          |> refusal.storage,
        )
        Ok(Receipt(
          request,
          Rejected,
          rejection.status,
          "",
          now,
          None,
          None,
          None,
          Some(rejection),
        ))
      }
    }
  })
}

fn insert(
  db: sqlight.Connection,
  request: Request,
  status: Status,
  http_status: Int,
  response: String,
  now: Int,
  delivery: Option(Delivery),
) -> Result(Nil, String) {
  operations_sql.insert_operation(
    db:,
    id: Some(request.id),
    fingerprint: request.fingerprint,
    kind: kind_name(request.kind),
    target: request.target,
    status: status_name(status),
    http_status:,
    response:,
    created_at: now,
    terminal_at: case delivery {
      Some(Awaiting) -> None
      _ -> Some(now)
    },
    delivery: option.map(delivery, delivery_name),
    client_id: request.client_id,
  )
}

pub fn pending(
  ledger: store.Store,
  session: String,
) -> Result(List(Pending), String) {
  store.snapshot(ledger, pending_in(_, session))
}

pub fn pending_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Pending), String) {
  operations_sql.pending(db:, session:)
  |> result.map(
    list.map(_, fn(row) {
      Pending(
        row.id,
        row.session,
        row.payload,
        row.accepted_at,
        row.acceptance_order,
        parse_kind(row.kind),
        row.blocking_reason,
        row.client_id,
      )
    }),
  )
}

pub fn block(
  ledger: store.Store,
  ids: List(String),
  reason: String,
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    list.try_each(ids, fn(id) {
      operations_sql.block_operation(db:, blocking_reason: Some(reason), id:)
    })
  })
}

/// the caller's transaction covers this too. it lands with the transcript write
pub fn shake_display(
  db: sqlight.Connection,
  session: String,
  seq: Int,
  dropped: List(ImageMetadata),
  markers: String,
) -> Result(Nil, String) {
  use rows <- result.try(operations_sql.submission_payloads(db:, session:, seq:))
  list.try_each(rows, fn(payload) {
    let display = decode_display(payload)
    let images =
      list.fold(dropped, display.images, fn(images, gone) {
        let #(before, after) =
          list.split_while(images, fn(image) { image != gone })
        list.append(before, list.drop(after, 1))
      })
    operations_sql.rewrite_submission(
      db:,
      payload: encode_display(
        Display(..display, text: display.text <> markers, images:),
      ),
      session:,
      seq:,
    )
  })
}

/// Called only within the transaction that appends these inputs.
pub fn committed(
  db: sqlight.Connection,
  session: String,
  submissions: List(Commit),
  first_seq: Int,
  last_seq: Int,
  turn_id: Option(String),
) -> Result(Nil, String) {
  list.try_each(submissions, fn(submission) {
    let Commit(id, offset, display) = submission
    case display.operation_id, offset {
      None, Some(offset) ->
        operations_sql.insert_submission(
          db:,
          session:,
          seq: first_seq + offset,
          operation_id: id,
          payload: encode_display(display),
        )
      _, _ ->
        commit_operation(
          db,
          session,
          id,
          offset,
          display,
          first_seq,
          last_seq,
          turn_id,
        )
    }
  })
}

fn commit_operation(
  db: sqlight.Connection,
  session: String,
  id: String,
  offset: Option(Int),
  display: Display,
  first_seq: Int,
  last_seq: Int,
  turn_id: Option(String),
) -> Result(Nil, String) {
  use accepted_at <- result.try(
    operations_sql.mail_accepted_at(db:, id:, recipient: session)
    |> albedo_sqlite.first(missing: "pending operation missing"),
  )
  let seq = case offset {
    Some(offset) -> first_seq + offset
    None -> last_seq
  }
  use _ <- result.try(case offset {
    Some(_) ->
      operations_sql.insert_submission(
        db:,
        session:,
        seq:,
        operation_id: id,
        payload: encode_display(display),
      )
    None ->
      operations_sql.insert_continuation(
        db:,
        operation_id: id,
        session:,
        seq:,
        payload: encode_display(display),
        timestamp: Some(accepted_at),
        turn_id:,
      )
  })
  operations_sql.commit_operation(db:, committed_seq: Some(seq), turn_id:, id:)
}

pub fn begin_turn_in(
  db: sqlight.Connection,
  session: String,
  id: String,
  now: Int,
  workspace: Option(String),
) -> Result(Nil, String) {
  // An existing run may finish or consume steering in its original workspace.
  // A new run must use the applied destination, checked in the input transaction.
  let allowed = case workspace {
    None -> operations_sql.can_resume_turn(db:, id:, session:)
    Some(workspace) ->
      operations_sql.can_start_turn(db:, id:, session:, workspace:)
  }
  use allowed <- result.try(
    allowed |> albedo_sqlite.first(missing: "turn admission unavailable"),
  )
  use _ <- result.try(case allowed {
    1 -> Ok(Nil)
    _ -> Error("workspace change must be applied before starting a turn")
  })
  operations_sql.start_turn(db:, id: Some(id), session:, started_at: now)
}

pub fn finish_turn_in(
  db: sqlight.Connection,
  id: String,
  state: TurnState,
  outcome: Option(#(String, String)),
  now: Int,
) -> Result(Nil, String) {
  use _ <- result.try(case state {
    Running -> Error("invalid terminal turn state")
    _ -> Ok(Nil)
  })
  let #(outcome_code, outcome_detail) = case outcome {
    Some(#(code, detail)) -> #(
      Some(http_api.scalar_prefix(code, 100)),
      Some(http_api.scalar_prefix(detail, 4096)),
    )
    None -> #(None, None)
  }
  use _ <- result.try(operations_sql.finish_turn(
    db:,
    state: turn_state_name(state),
    ended_at: Some(now),
    outcome_code:,
    outcome_detail:,
    id:,
  ))
  operations_sql.finish_turn_operations(db:, turn_id: Some(id))
}

/// Failed turns of `session` that recorded an outcome, keyed by run id.
pub fn failed_turns(
  ledger: store.Store,
  session: String,
) -> Result(List(#(String, #(String, String))), String) {
  store.reading(ledger, fn(db) {
    use rows <- result.map(operations_sql.failed_turns(db:, session:))
    list.map(rows, fn(row) {
      #(row.id, #(row.outcome_code, row.outcome_detail))
    })
  })
}

/// Startup records the lost run's outcome before another run can resume work.
pub fn abandon_unfinished(db: sqlight.Connection) -> Result(Nil, String) {
  let now = albedo_clock.system_ms()
  use runs <- result.try(operations_sql.running_turns(db:))
  store.transaction(db, fn() {
    list.try_each(runs, finish_turn_in(db, _, Abandoned, None, now))
  })
}

/// The inputs a turn consumed, in acceptance order, with their kinds.
pub fn turn_inputs(
  ledger: store.Store,
  turn_id: String,
) -> Result(List(#(String, Kind)), String) {
  store.query(ledger, fn(db) {
    operations_sql.turn_operations(db:, turn_id:)
    |> result.map(list.map(_, fn(row) { #(row.id, parse_kind(row.kind)) }))
  })
}

/// At startup, before anything consumes input: an editor prompt that never
/// started is cancelled rather than run with nobody watching. This is the one
/// exception to waiting inputs surviving a restart.
pub fn cancel_acp_pending_in(db: sqlight.Connection) -> Result(Nil, String) {
  use ids <- result.try(operations_sql.cancel_acp(db:))
  cancel_rows_in(db, ids)
}

/// Cancels every input of a person's still waiting for `session`, answering
/// their ids.
pub fn cancel(
  ledger: store.Store,
  session: String,
) -> Result(List(String), String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use ids <- result.try(identified_in(db, session))
      cancel_rows_in(db, ids) |> result.replace(ids)
    })
  })
}

/// Cancels only the waiting inputs selected by submission ownership.
pub fn cancel_inputs(
  ledger: store.Store,
  session: String,
  ids: List(String),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use waiting <- result.try(identified_in(db, session))
      cancel_rows_in(db, list.filter(ids, list.contains(waiting, _)))
    })
  })
}

/// Cancel the captured prefix only; later admissions belong to a newer request.
pub fn cancel_through(
  ledger: store.Store,
  session: String,
  through_order: Int,
) -> Result(List(String), String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use ids <- result.try(operations_sql.cancel_through(
        db:,
        session:,
        through_order:,
      ))
      cancel_rows_in(db, ids) |> result.replace(ids)
    })
  })
}

/// Called only after the session owner and kernel have stopped.
pub fn finish_deleted_session_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(interrupt_compactions_in(db, session))
  use runs <- result.try(operations_sql.session_turns(db:, session:))
  list.try_each(runs, finish_turn_in(
    db,
    _,
    Interrupted,
    None,
    albedo_clock.system_ms(),
  ))
}

/// Cancel pending inputs for exactly the claimed deletion membership.
pub fn cancel_deletion_in(
  db: sqlight.Connection,
  claim: String,
) -> Result(Nil, String) {
  use ids <- result.try(operations_sql.cancel_deletion(db:, claim:))
  cancel_rows_in(db, ids)
}

/// Cancel every input of a person's still waiting for `session`; letters and
/// notices in its inbox keep waiting.
pub fn cancel_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use ids <- result.try(identified_in(db, session))
  cancel_rows_in(db, ids)
}

/// The waiting inbox rows of `session` that have a pending receipt.
fn identified_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  operations_sql.pending_ids(db:, session:)
}

/// A cancelled input leaves the inbox the way `mail.drop_in` drops a row.
fn cancel_rows_in(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(Nil, String) {
  let now = albedo_clock.system_ms()
  list.try_each(ids, fn(id) {
    use _ <- result.try(operations_sql.cancel_operation(
      db:,
      terminal_at: Some(now),
      id:,
    ))
    operations_sql.drop_cancelled_mail(db:, dropped_at: Some(now), id:)
  })
}

/// Each call removes at most 128 terminal receipts; pending work never ages out.
pub fn prune(ledger: store.Store) -> Result(Nil, String) {
  prune_at(ledger, albedo_clock.system_ms())
}

/// `prune` as of `now`, in milliseconds, so a test can age receipts past
/// retention without waiting a week.
pub fn prune_at(ledger: store.Store, now: Int) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(operations_sql.prune_operations(
      db:,
      before: now - retention_ms,
    ))
    operations_sql.prune_turns(db:, before: now - retention_ms)
  })
}

pub fn validate_id(id: String, now: Int) -> Result(Nil, Refusal) {
  http_api.validate_id(id, now)
  |> result.map_error(fn(failure) {
    case failure {
      http_api.IdentityInvalid -> refusal.IdInvalid
      http_api.IdentityFuture -> refusal.IdFuture
      http_api.IdentityExpired -> refusal.IdExpired
    }
  })
}

/// Identified compactions use the operation identity and retention rules, but
/// never enter the input inbox. A receipt with no terminal time owns admission.
pub fn admit_compaction_in(
  db: sqlight.Connection,
  request: Request,
  response: String,
  available: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(#(Receipt, Bool), Refusal) {
  store.transaction_with(db, refusal.Unavailable, fn() {
    use previous <- result.try(check_in(db, request))
    case previous {
      Some(receipt) -> Ok(#(receipt, False))
      None -> {
        use _ <- result.try(available(db))
        use active <- result.try(
          operations_sql.compacting_sessions(db:)
          |> refusal.storage,
        )
        use _ <- result.try(
          case
            list.length(active) >= 64 || list.contains(active, request.target)
          {
            True -> Error(refusal.Busy("compaction admission is full"))
            False -> Ok(Nil)
          },
        )
        use receipt <- result.try(
          admit_in(db, request, 202, response, None, fn(db) {
            operations_sql.reopen_operation(db:, id: request.id)
            |> refusal.storage
          }),
        )
        Ok(#(receipt, True))
      }
    }
  })
}

pub fn finish_compaction_in(
  db: sqlight.Connection,
  id: String,
  response: String,
) -> Result(Nil, String) {
  operations_sql.finish_compaction(
    db:,
    response:,
    terminal_at: Some(albedo_clock.system_ms()),
    id:,
  )
}

/// No compaction is replayed after losing its session owner. The result may
/// include effects committed before death; a new ID is an explicit new action.
pub fn interrupt_compactions_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(operations_sql.interrupt_session(db:, session:))

  operations_sql.interrupt_compactions(
    db:,
    terminal_at: Some(albedo_clock.system_ms()),
    session:,
  )
}

pub fn active_compaction_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Bool, String) {
  operations_sql.active_compaction(db:, session:)
  |> result.map(fn(rows) { !list.is_empty(rows) })
}

pub fn recover_compactions_in(db: sqlight.Connection) -> Result(Nil, String) {
  use sessions <- result.try(operations_sql.distinct_compacting_sessions(db:))
  list.try_each(sessions, interrupt_compactions_in(db, _))
}
