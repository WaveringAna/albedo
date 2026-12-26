import albedo/commands/shell_commands
import albedo/generated/sql/commands/shell_commands_sql
import albedo/generated/sql/history/conversation/continuations_sql
import albedo/generated/sql/history/conversation/move_map_sql
import albedo/generated/sql/history/conversation/range_entries_sql
import albedo/generated/sql/history/conversation/range_sizes_sql
import albedo/generated/sql/history/conversation_sql
import albedo/generated/sql/session/family_sql
import albedo/generated/sql/session/session_configuration_sql
import albedo/generated/sql/storage/agent_conversations_sql
import albedo/generated/sql/storage/operations_sql
import albedo/generated/sql/storage/requests_sql
import albedo/generated/sql/storage/session_personas_sql
import albedo/generated/sql/transfer/moves_sql
import albedo/generated/sql/usage/stats_sql
import albedo/generated/sql/usage/usage_hours_sql
import albedo/history/conversation_transcript
import albedo/history/tool_results
import albedo/kernel/cell_storage
import albedo/refusal.{type Refusal}
import albedo/session/family
import albedo/session/session_configuration
import albedo/session/session_lookup
import albedo/session/session_workspace
import albedo/storage/images
import albedo/storage/mail
import albedo/storage/migrations/conversation_columns
import albedo/storage/operations
import albedo/storage/requests
import albedo/storage/session_prompts
import albedo/storage/session_rows
import albedo/storage/transcript_rows
import albedo/usage/cache_fade
import albedo/usage/usage
import albedo_bytes/scalars
import albedo_env/log
import albedo_model as types
import albedo_sdk/context_block
import albedo_sdk/conversation_text
import albedo_sdk/history
import albedo_sdk/images as image_store
import albedo_sdk/letter as mail_value
import albedo_sdk/message_content as events
import albedo_sdk/prompts
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info.{Importing, Info, Interrupted, Model, Tool}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/transcript_codec.{type SourceRow} as codec
import albedo_sqlite
import albedo_sqlite/generated/sql/schema_sql
import gleam/bool
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

pub type Info =
  session_info.Info

pub type RunCompletion {
  RunCompletion(
    session_id: String,
    run_id: String,
    stage: Stage,
    state: operations.TurnState,
    outcome: Option(#(String, String)),
  )
}

pub type Preview {
  Preview(text: String, transcript_count: Int, truncated: Bool)
}

pub type CapturedInfo {
  CapturedInfo(
    info: Info,
    pending_inputs: List(operations.Pending),
    input_order: Int,
    history_high_water: Int,
    created_at: Option(Int),
    activity_at: Option(Int),
    revision: Int,
    family: family.Facts,
    continuation_high_water: Int,
    automatic_name: String,
    configuration: session_configuration.Configuration,
    preview: Preview,
    current_request: Option(mail.Request),
  )
}

/// Captures metadata and the transcript boundary in one read snapshot.
pub fn capture(
  ledger: store.Store,
  id: String,
) -> Result(CapturedInfo, Refusal) {
  store.snapshot(ledger, fn(db) { capture_in(db, id) })
}

/// Capture using the caller's connection so a collection shares one boundary.
pub fn capture_in(
  db: sqlight.Connection,
  id: String,
) -> Result(CapturedInfo, Refusal) {
  use info <- result.try(session_lookup.info_in(db, id))
  use metadata <- result.try(
    conversation_sql.capture_in(db: db, id: id)
    |> result.map(
      list.map(_, fn(row) {
        let order = row.row_order
        let high_water = row.high_water
        let created = row.created
        let activity = row.activity
        let revision = row.revision
        let continuation_high_water = row.continuation_high_water
        let preview_text = row.preview_text
        let transcript_count = row.transcript_count
        let preview_truncated = row.preview_truncated != 0
        #(
          order,
          high_water,
          created,
          activity,
          revision,
          continuation_high_water,
          Preview(preview_text, transcript_count, preview_truncated),
        )
      }),
    )
    |> albedo_sqlite.first(missing: "session not found")
    |> refusal.storage,
  )
  use pending <- result.try(operations.pending_in(db, id) |> refusal.storage)
  use configuration <- result.try(
    session_configuration.read_in(db, id) |> refusal.storage,
  )
  use current_request <- result.try(
    mail.parent_request_in(db, id) |> refusal.storage,
  )
  Ok(CapturedInfo(
    info,
    pending,
    metadata.0,
    metadata.1,
    metadata.2,
    metadata.3,
    metadata.4,
    configuration.family,
    metadata.5,
    configuration.automatic_name,
    configuration,
    metadata.6,
    current_request,
  ))
}

/// The resolved configuration retained in an immutable creation receipt.
pub fn resolved_creation(info: Info) -> String {
  json.object([
    #("workspace", json.string(info.cwd)),
    #("provider_profile", json.string(info.provider)),
    #("model", json.string(info.model)),
    #("effort", json.nullable(info.effort, json.string)),
  ])
  |> json.to_string
}

pub type Creation {
  Creation(
    request: operations.Request,
    submitted: String,
    resolved: String,
    name: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
}

pub type CreationRecord =
  conversation_sql.CreationReceiptRow

pub type ChildCreation {
  ChildCreation(
    info: Info,
    creation: Creation,
    parent_id: String,
    name: String,
    input: operations.Request,
    payload: BitArray,
    task: mail_value.Letter,
  )
}

pub fn creation(
  ledger: store.Store,
  id: String,
) -> Result(Option(CreationRecord), String) {
  store.reading(ledger, creation_in(_, id))
}

/// `creation` inside a query or snapshot the caller already holds.
pub fn creation_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(CreationRecord), String) {
  use rows <- result.map(conversation_sql.creation_receipt(db:, id:))
  list.first(rows) |> option.from_result
}

const creation_prune_batch = 128

pub fn prune_creation(ledger: store.Store) -> Result(Nil, String) {
  let deleted_before = usage.now() - operations.retention_ms
  store.writing(ledger, conversation_sql.prune_creation(
    db: _,
    limit: creation_prune_batch,
    deleted_at: deleted_before,
  ))
}

pub fn record_creation_in(
  db: sqlight.Connection,
  id: String,
  creation: Creation,
) -> Result(Nil, String) {
  use _ <- result.try(conversation_sql.record_creation_in(
    db: db,
    session_id: Some(id),
    submitted: Some(creation.submitted),
    resolved: Some(creation.resolved),
    decided_at: Some(usage.now()),
  ))
  conversation_sql.set_created_session_name(
    db: db,
    name: option.then(creation.name, session_configuration.clean_name),
    id: id,
  )
}

pub fn create_identified(
  ledger: store.Store,
  info: Info,
  creation: Creation,
  context_window: Option(Int),
) -> Result(operations.Receipt, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(creation_available_in(db, info.id))
      operations.admit_in(
        db,
        creation.request,
        201,
        creation.submitted,
        None,
        fn(db) {
          use _ <- result.try(refusal.storage(create_in(db, info)))
          use _ <- result.try(
            session_prompts.bind_in(
              db,
              info.id,
              creation.prompts,
              creation.assistant_name,
            )
            |> refusal.storage,
          )
          use _ <- result.try(
            refusal.storage(session_configuration.save_context_window_in(
              db,
              info.id,
              context_window,
            )),
          )
          refusal.storage(record_creation_in(db, info.id, creation))
        },
      )
    })
  })
}

/// An ACP session: the durable marker and its overlay identities commit
/// with the session and its creation receipt.
pub fn create_acp_identified(
  ledger: store.Store,
  info: Info,
  creation: Creation,
  identities: String,
) -> Result(operations.Receipt, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(creation_available_in(db, info.id))
      operations.admit_in(
        db,
        creation.request,
        201,
        creation.submitted,
        None,
        fn(db) {
          use _ <- result.try(refusal.storage(create_in(db, info)))
          use _ <- result.try(
            refusal.storage(conversation_sql.create_acp_identified(
              db: db,
              acp_overlay_identities: identities,
              id: info.id,
            )),
          )
          refusal.storage(record_creation_in(db, info.id, creation))
        },
      )
    })
  })
}

/// Record the overlay an ACP session now requires.
pub fn set_acp_identities(
  ledger: store.Store,
  id: String,
  identities: String,
) -> Result(Nil, String) {
  store.query(ledger, conversation_sql.set_acp_identities(
    db: _,
    acp_overlay_identities: identities,
    id: id,
  ))
}

pub fn create_child_identified(
  ledger: store.Store,
  child: ChildCreation,
) -> Result(operations.Receipt, Refusal) {
  use limits <- result.try(refusal.storage(family.limits()))
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(creation_available_in(db, child.info.id))
      operations.admit_in(
        db,
        child.creation.request,
        201,
        child.creation.submitted,
        None,
        fn(db) {
          use above <- result.try(
            refusal.storage(session_configuration.read_in(db, child.parent_id)),
          )
          let info = Info(..child.info, cwd: above.workspace)
          let creation =
            Creation(..child.creation, resolved: resolved_creation(info))
          use _ <- result.try(
            case
              child.input.target == child.info.id
              && child.input.kind != operations.Create
              && child.task.id == child.input.id
              && child.task.recipient == child.info.id
              && child.task.sender == Some(child.parent_id)
              && child.task.kind == mail_value.Task
            {
              True -> Ok(Nil)
              False -> Error(refusal.Unavailable("invalid child task identity"))
            },
          )
          use _ <- result.try(case operations.check_in(db, child.input) {
            Ok(None) -> Ok(Nil)
            Ok(Some(_)) -> Error(refusal.InputConflict)
            Error(error) -> Error(error)
          })
          use _ <- result.try(refusal.storage(create_in(db, info)))
          use _ <- result.try(
            session_prompts.bind_in(
              db,
              info.id,
              creation.prompts,
              creation.assistant_name,
            )
            |> refusal.storage,
          )
          use _ <- result.try(family.link_in(
            db,
            child.info.id,
            child.parent_id,
            child.name,
            limits,
          ))
          use _ <- result.try(
            refusal.storage(record_creation_in(db, child.info.id, creation)),
          )
          operations.admit_pending_in(
            db,
            child.input,
            put_child_task_in(_, child),
            202,
            "{}",
          )
          |> result.replace(Nil)
        },
      )
    })
  })
}

fn put_child_task_in(
  db: sqlight.Connection,
  child: ChildCreation,
) -> Result(Nil, Refusal) {
  case
    mail.put(
      db,
      child.task,
      mail.Stored(
        ..mail.stored(child.task.kind),
        display: Some(mail.display(child.task)),
        payload: Some(child.payload),
      ),
    )
  {
    Ok(True) -> Ok(Nil)
    Ok(False) -> Error(refusal.Unavailable("child task inbox is full"))
    Error(error) -> Error(refusal.Unavailable(error))
  }
}

/// Creation preconditions apply before receipt recovery. A retained decision
/// describes the original creation; it cannot authorize replacing its resource.
pub fn creation_available_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Nil, Refusal) {
  use #(exists, deleted) <- result.try(
    conversation_sql.creation_available_in(db: db, id: id, session_id: id)
    |> result.map(
      list.map(_, fn(row) {
        let exists = row.already_exists
        let deleted = row.deleted
        #(exists == 1, deleted == 1)
      }),
    )
    |> albedo_sqlite.first(missing: "creation lookup failed")
    |> refusal.storage,
  )
  case exists, deleted {
    True, _ -> Error(refusal.SessionExists)
    False, True -> Error(refusal.SessionDeleted)
    False, False -> Ok(Nil)
  }
}

/// Completion and receipt expiry start together. Transcript consumption alone
/// cannot retire an input whose worker is still running.
pub fn finish_turn(
  ledger: store.Store,
  completion: RunCompletion,
  record_answer: fn(sqlight.Connection) -> Result(Nil, String),
) -> Result(Int, String) {
  let now = usage.now()
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(operations.finish_turn_in(
        db,
        completion.run_id,
        completion.state,
        completion.outcome,
        now,
      ))
      use _ <- result.try(record_answer(db))
      conversation_sql.finish_turn(
        db: db,
        stage: session_info.stage_name(completion.stage),
        activity_at: Some(now),
        id: completion.session_id,
      )
      |> result.replace(now)
    })
  })
}

/// Where a session's turn stood at its last commit. A daemon restart resumes
/// a session left at `Model` or `Tool`; `Interrupted` is a turn that ended
/// cancelled or failed and is not resumed. `Importing` is a session a transfer
/// has inserted but not yet activated (`transfer/transfers`); it is not resumed.
pub type Stage =
  session_info.Stage

/// A restart picks up a turn that was waiting on the model or a tool.
pub fn resumable(stage: Stage) -> Bool {
  stage == Model || stage == Tool
}

/// Marks `session`'s resumable turn interrupted, for a turn no restart can
/// pick up: albedo's model loop cannot continue what an external agent ran.
pub fn interrupt_turn_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  conversation_sql.interrupt_turn(
    db:,
    interrupted: session_info.stage_name(Interrupted),
    session:,
    model: session_info.stage_name(Model),
    tool: session_info.stage_name(Tool),
  )
}

pub fn initialise(store: store.Store) -> Result(Nil, String) {
  use _ <- result.try(
    store.query(store, fn(db) {
      store.transaction(db, fn() {
        use _ <- result.try(conversation_sql.create_sessions_and_transcript(db:))
        use _ <- result.try(images.initialise_in(db))
        use _ <- result.try(requests_sql.create_schema(db:))
        use _ <- result.try(usage_hours_sql.create_usage_hours(db:))
        use _ <- result.try(stats_sql.create_stats_tables(db:))
        use _ <- result.try(stats_sql.add_wrapped_progress(db:))
        use _ <- result.try(operations_sql.create_schema(db:))
        use _ <- result.try(conversation_sql.create_history_metadata(db:))
        use _ <- result.try(operations.recover_compactions_in(db))
        use _ <- result.try(conversation_columns.apply(db))
        use _ <- result.try(session_personas_sql.initialise_schema(db:))
        use _ <- result.try(agent_conversations_sql.initialise_schema(db:))
        use _ <- result.try(agent_conversations_sql.upgrade_agent_conversations(
          db:,
        ))
        use _ <- result.try(conversation_sql.index_transcript_uploads(db:))
        use _ <- result.try(session_configuration.initialise_in(db))
        use _ <- result.try(session_workspace.initialise_in(db))
        use _ <- result.try(conversation_sql.upgrade_session_preview_columns(
          db: db,
        ))
        use _ <- result.try(conversation_sql.upgrade_transcript_link_columns(
          db: db,
        ))
        // Rows written before calls were linked stay unlinked: `since` is
        // the last of them, and no call claims to have first sent them.
        use _ <- result.try(conversation_sql.install_transcript_tracking(db:))
        use _ <- result.try(shell_commands.initialise_in(db))
        use _ <- result.try(operations.initialise(db))
        use _ <- result.try(operations.abandon_unfinished(db))
        // An editor's interrupted turn is not continued after a restart: the
        // editor sends a new prompt once it resumes.
        use _ <- result.try(conversation_sql.interrupt_acp_turns(
          db:,
          interrupted: session_info.stage_name(Interrupted),
          model: session_info.stage_name(Model),
          tool: session_info.stage_name(Tool),
        ))
        use _ <- result.try(conversation_sql.initialise(db: db))
        use _ <- result.try(recover_sessions(db))
        use _ <- result.try(conversation_sql.index_session_activity(db:))
        conversation_sql.index_session_origin(db:)
      })
    }),
  )
  // A session's waiting inputs are its inbox rows.
  use _ <- result.try(mail.initialise(store))
  index_saved_entries(store)
}

/// Maintain bounded preview and call metadata in the source commit, and mark
/// the row indexed. `write_response_entries` inserts its rows already marked.
pub fn index_entry_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  use _ <- result.try(index_metadata_in(db, session, position, input, kind))
  conversation_sql.mark_entry_indexed(db: db, seq: position, session: session)
}

/// Write a row's call and preview metadata without marking it indexed.
fn index_metadata_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  use _ <- result.try(
    events.calls(input)
    |> list.index_map(fn(call, index) { #(call, index) })
    |> list.try_each(fn(indexed) {
      let #(call, index) = indexed
      conversation_sql.index_entry_in(
        db: db,
        session: session,
        call_id: call.id,
        seq: position,
        name: call.name,
        call_index: index,
        arguments_bytes: string.code_unit_size(
          transcript.argument_json(call.arguments) |> json.to_string,
        ),
      )
    }),
  )
  index_preview_in(db, session, position, input, kind)
}

fn index_preview_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  case latest_user([#(input, kind)]) {
    None -> Ok(Nil)
    Some(text) -> {
      let prefix = scalars.take(text, 256)
      conversation_sql.index_preview_in(
        db: db,
        preview_text: prefix,
        preview_truncated: case prefix == text {
          True -> 0
          False -> 1
        },
        position:,
        session:,
      )
    }
  }
}

/// Point the preview at `latest`, the newest user text among the rows that
/// remain, once rows after `position` were removed. `index_entry_in` only moves
/// a preview forward, so a removal has to reset it.
pub fn reset_preview_in(
  db: sqlight.Connection,
  session: String,
  latest: Option(String),
  position: Int,
) -> Result(Nil, String) {
  let text = option.unwrap(latest, "")
  let prefix = scalars.take(text, 256)
  conversation_sql.reset_preview_in(
    db: db,
    preview_text: prefix,
    preview_truncated: case prefix == text {
      True -> 0
      False -> 1
    },
    preview_position: case latest {
      Some(_) -> position
      None -> 0
    },
    id: session,
  )
}

/// Replaces an unreadable saved row with a note saying so and moves its bytes
/// to `transcript_quarantine`; returns the note.
pub fn heal_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  payload: BitArray,
) -> Result(types.Input, String) {
  let body =
    "A transcript item here could not be read and was set aside (row "
    <> int.to_string(position)
    <> ")."
  let note = types.User("<system-note>" <> body <> "</system-note>")
  let healed_kind = transcript.Note("note", body)
  use _ <- result.try(conversation_sql.heal_in(
    db: db,
    seq: Some(position),
    session: session,
    payload: payload,
  ))
  use _ <- result.try(conversation_sql.replace_quarantined_entry(
    db: db,
    payload: codec.pack(note),
    row_class: Some(transcript.row_class(note)),
    row_kind: Some(transcript.kind_json(healed_kind)),
    seq: position,
  ))
  log.warning(
    "transcript row "
    <> int.to_string(position)
    <> " of session "
    <> session
    <> " could not be read; its bytes moved to transcript_quarantine",
  )
  Ok(note)
}

/// Moves saved rows of `session` by (from, to) seqs, and with them the rows
/// other tables key by seq. Positions stay; only what sits at them changes.
fn move_rows_in(
  db: sqlight.Connection,
  session: String,
  moves: List(#(Int, Int)),
) -> Result(Nil, String) {
  use <- bool.guard(moves == [], Ok(Nil))
  // The caller's transaction drops the worktable on rollback. A successful
  // move drops it before returning, so a later move can use this connection.
  use _ <- result.try(move_map_sql.create(db:))
  use _ <- result.try(move_map_sql.stage(db:, moves: encode_moves(moves)))
  use rows <- result.try(move_map_sql.rows_to_move(db:, session:))
  let by_seq =
    list.fold(rows, dict.new(), fn(by_seq, row) {
      dict.insert(by_seq, row.seq, row)
    })
  use _ <- result.try(
    list.try_each(moves, fn(move) {
      use row <- result.try(
        dict.get(by_seq, move.0)
        |> result.replace_error("transcript row to move is missing"),
      )
      conversation_sql.replace_moved_row(
        db:,
        session:,
        seq: move.1,
        payload: row.payload,
        timestamp: row.timestamp,
        provider: row.provider,
        thought_ms: row.thought_ms,
        row_class: row.row_class,
        turn_id: row.turn_id,
        calls_indexed: row.calls_indexed,
        summary_indexed: row.summary_indexed,
        phase: row.phase,
        stamped: row.stamped,
        row_kind: row.row_kind,
      )
    }),
  )
  let reindex = [
    move_map_sql.remap_call_positions,
    move_map_sql.remap_submission_positions,
    move_map_sql.remap_continuation_positions,
    move_map_sql.remap_request_positions,
  ]
  use _ <- result.try(list.try_each(reindex, fn(query) { query(db, session) }))
  use _ <- result.try(move_map_sql.remap_operation_positions(db:))
  // A quarantined row is keyed by its seq, so moved ones step aside first.
  use _ <- result.try(move_map_sql.park_quarantine_positions(db:, session:))
  use _ <- result.try(move_map_sql.restore_quarantine_positions(db:, session:))
  move_map_sql.drop(db:)
}

fn encode_moves(moves: List(#(Int, Int))) -> String {
  json.to_string(
    json.array(moves, fn(move) { json.array([move.0, move.1], json.int) }),
  )
}

/// Saves the moves `tool_results.settle_entries` made to a loaded transcript.
pub fn move_rows(
  store: store.Store,
  session: String,
  moves: List(#(Int, Int)),
) -> Result(Nil, String) {
  use <- bool.guard(moves == [], Ok(Nil))
  store.query(store, fn(db) {
    store.transaction(db, fn() { move_rows_in(db, session, moves) })
  })
}

/// Settles the rows since the calls that `inputs` answer, so a note saved
/// while those calls ran moves after their results. Rows that cannot be read
/// leave the transcript as it is.
fn settle_results_in(
  db: sqlight.Connection,
  session: String,
  inputs: List(types.Input),
) -> Result(List(#(Int, Int)), String) {
  let answered = tool_results.answered(inputs)
  use <- bool.guard(answered == [], Ok([]))
  let call_ids = json.to_string(json.array(answered, json.string))
  use row <- result.try(
    conversation_sql.earliest_answered_call(db:, session:, call_ids:)
    |> albedo_sqlite.first(missing: "tool call position"),
  )
  let start = row
  case start {
    None -> Ok([])
    Some(start) -> settle_since_in(db, session, start)
  }
}

fn settle_since_in(
  db: sqlight.Connection,
  session: String,
  start: Int,
) -> Result(List(#(Int, Int)), String) {
  use rows <- result.try(
    conversation_sql.settle_since_in(db: db, session: session, seq: start)
    |> result.map(
      list.map(_, fn(row) {
        let seq = row.seq
        let payload = row.payload
        let row_class = row.row_class
        #(seq, payload, row_class)
      }),
    ),
  )
  let entries =
    list.try_map(rows, fn(row) {
      let #(seq, payload, row_class) = row
      // Only provider items and tool results are read; any other row only
      // has to stay a row that is neither.
      let input = case row_class {
        Some("other") | None -> codec.unpack(payload, unread)
        Some(_) -> Ok(types.User(""))
      }
      use input <- result.map(input)
      transcript.Entry(
        input,
        None,
        None,
        None,
        Some(transcript.SourceRef(session, seq)),
        None,
        False,
      )
    })
  case entries {
    Error(_) -> Ok([])
    Ok(entries) -> {
      let #(_, moves) = tool_results.settle_entries(entries)
      use _ <- result.try(move_rows_in(db, session, moves))
      Ok(moves)
    }
  }
}

fn remap_seq(moves: List(#(Int, Int)), seq: Int) -> Int {
  case list.find(moves, fn(move) { move.0 == seq }) {
    Ok(move) -> move.1
    Error(_) -> seq
  }
}

fn remap_entries(
  entries: List(transcript.Entry),
  moves: List(#(Int, Int)),
) -> List(transcript.Entry) {
  list.map(entries, fn(entry) {
    case entry.source {
      Some(transcript.SourceRef(session, seq)) ->
        transcript.Entry(
          ..entry,
          source: Some(transcript.SourceRef(session, remap_seq(moves, seq))),
        )
      None -> entry
    }
  })
}

const index_page_rows = 128

/// Index saved rows in bounded store turns. Indexed rows are skipped, so
/// an interrupted startup resumes its scan instead of loading the whole ledger.
fn index_saved_entries(ledger: store.Store) -> Result(Nil, String) {
  use count <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use rows <- result.try(conversation_sql.pending_entry_index(
          db:,
          limit: index_page_rows,
        ))
        use _ <- result.try(
          list.try_each(rows, fn(row) {
            use input <- result.try(case codec.unpack(row.payload, unread) {
              Ok(input) -> Ok(input)
              Error(Nil) -> heal_in(db, row.session, row.seq, row.payload)
            })
            let kind = parse_saved_kind(row.row_kind)
            use _ <- result.try(case row.calls_indexed != 0 {
              True -> index_preview_in(db, row.session, row.seq, input, kind)
              False -> index_metadata_in(db, row.session, row.seq, input, kind)
            })
            conversation_sql.mark_entry_indexed(
              db:,
              seq: row.seq,
              session: row.session,
            )
          }),
        )
        Ok(list.length(rows))
      })
    }),
  )
  case count == index_page_rows {
    True -> index_saved_entries(ledger)
    False -> Ok(Nil)
  }
}

fn recover_sessions(db: sqlight.Connection) -> Result(Nil, String) {
  use sessions <- result.try(conversation_sql.sessions_to_recover(db:))
  list.try_each(sessions, fn(session) {
    let conversation_sql.SessionsToRecoverRow(id, saved_title, activity_seq) =
      session
    use last_seq <- result.try(
      conversation_sql.transcript_head(db: db, session: id)
      |> albedo_sqlite.first(missing: "could not recover session activity"),
    )
    use recovered_title <- result.try(recover_session_title_in(
      db,
      id,
      saved_title,
      activity_seq,
    ))
    conversation_sql.recover_title_and_activity(
      db:,
      id:,
      title: recovered_title,
      last_seq: Some(last_seq),
    )
  })
}

fn recover_session_title_in(
  db: sqlight.Connection,
  id: String,
  saved_title: String,
  activity_seq: Int,
) -> Result(String, String) {
  use <- bool.guard(
    when: saved_title != ""
      && { saved_title != "new session" || activity_seq >= 0 },
    return: Ok(saved_title),
  )
  conversation_sql.recovery_title_entries(db:, session: id)
  |> result.map(fn(rows) {
    rows
    |> list.filter_map(fn(row) {
      codec.unpack(row.payload, unread)
      |> result.map(fn(input) { #(input, parse_saved_kind(row.row_kind)) })
    })
    |> latest_user
    |> title_or_default
  })
}

pub fn assign_provider(
  store: store.Store,
  provider: String,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.assign_provider(
    db: _,
    provider: Some(provider),
  ))
}

/// A session's note that its rows up to `through` tagged `from` were written
/// by the profile now named `to`, or by a profile that is gone when `to` is
/// `retired`.
pub type ProfileRename {
  ProfileRename(from: String, to: String, through: Int)
}

/// Moves every session on a renamed profile to its new name. Rewriting the
/// provider tag of each row would rewrite every payload, so each session with
/// rows from it (`session_profiles`, whether it still runs on it or not) notes
/// the rename instead, and its rows are read under the new name. The
/// configuration revision moves too, so a client holding the old name reads
/// again.
///
/// Rows belong to the profile that wrote them, not to its name. A rename never
/// takes a name a profile holds, so rows already tagged `to` were written by a
/// profile that is gone, and they are retired first: the renamed profile does
/// not take them over.
pub fn rename_provider(
  store: store.Store,
  from: String,
  to: String,
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(retire_in(db, to))
      // Notes already naming `from` now name `to`, so one note is one step.
      use _ <- result.try(conversation_sql.redirect_profile_renames(
        db: db,
        to_name: to,
        to_name_2: from,
      ))
      use _ <- result.try(conversation_sql.record_profile_rename(
        db: db,
        from_name: from,
        to_name: to,
        provider: from,
      ))
      conversation_sql.rename_session_provider(
        db: db,
        provider: Some(to),
        provider_2: from,
      )
    })
  })
}

/// Retires a deleted profile's rows: they belong to no profile now, and a
/// profile that later takes the name does not take them over.
pub fn retire_provider(
  store: store.Store,
  name: String,
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() { retire_in(db, name) })
  })
}

/// Notes that rows tagged `name`, and rows a rename gave to `name`, belong to
/// no profile (`retired`).
fn retire_in(db: sqlight.Connection, name: String) -> Result(Nil, String) {
  use _ <- result.try(conversation_sql.redirect_profile_renames(
    db: db,
    to_name: retired,
    to_name_2: name,
  ))
  conversation_sql.record_profile_rename(
    db: db,
    from_name: name,
    to_name: retired,
    provider: name,
  )
}

/// The profile name of a row whose profile is gone. No profile has an empty
/// name, so such a row never replays to one.
pub const retired = ""

/// The renames a session noted, oldest first.
pub fn profile_renames(
  store: store.Store,
  session: String,
) -> Result(List(ProfileRename), String) {
  store.reading(store, fn(connection) {
    conversation_sql.profile_renames(db: connection, session: session)
    |> result.map(
      list.map(_, fn(row) {
        let from = row.from_name
        let to = row.to_name
        let through = row.through_seq
        ProfileRename(from, to, through)
      }),
    )
  })
}

/// The profile a row tagged `provider` at `seq` belongs to now: the earliest
/// note that covers it, since a later one renamed a profile that reused the
/// name. `retired` when that profile is gone.
pub fn renamed(
  renames: List(ProfileRename),
  provider: String,
  seq: Int,
) -> String {
  list.find(renames, fn(rename) {
    rename.from == provider && seq <= rename.through
  })
  |> result.map(fn(rename) { rename.to })
  |> result.unwrap(provider)
}

pub fn assign_session_provider(
  store: store.Store,
  id: String,
  provider: String,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.assign_session_provider(
    db: _,
    provider: Some(provider),
    id: id,
  ))
}

pub fn list(store: store.Store) -> Result(List(Info), String) {
  store.reading(store, session_rows.list_visible)
}

/// When each session last committed a turn, or was created, in milliseconds.
pub fn activity(store: store.Store) -> Result(List(#(String, Int)), String) {
  store.reading(store, fn(db) {
    conversation_sql.session_activity(
      db:,
      importing: session_info.stage_name(Importing),
    )
    |> result.map(list.map(_, fn(row) { #(row.id, row.activity) }))
  })
}

/// Remove a stopped, claimed member and its dependent records atomically.
pub fn delete_claimed(
  ledger: store.Store,
  id: String,
  claim: family.DeletionClaim,
  cleaners: List(fn(sqlight.Connection, String) -> Result(Nil, String)),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use token <- result.try(
        conversation_sql.delete_claimed(db: db, id: id)
        |> albedo_sqlite.first(missing: "session not found"),
      )
      use _ <- result.try(case token == Some(claim.token) {
        True -> Ok(Nil)
        False -> Error("deletion claim changed")
      })
      use children <- result.try(
        family_sql.count_children(db: db, parent: id)
        |> albedo_sqlite.first(missing: "family unavailable"),
      )
      use _ <- result.try(case children {
        0 -> Ok(Nil)
        _ -> Error("a captured child could not be removed")
      })
      delete_in(db, id, cleaners)
    })
  })
}

fn delete_in(
  db: sqlight.Connection,
  id: String,
  cleaners: List(fn(sqlight.Connection, String) -> Result(Nil, String)),
) -> Result(Nil, String) {
  use _ <- result.try(operations.cancel_in(db, id))
  use _ <- result.try(operations.finish_deleted_session_in(db, id))
  use _ <- result.try(conversation_sql.delete_in(
    db: db,
    session_id: Some(id),
    deleted_at: Some(usage.now()),
  ))
  use hashes <- result.try(images.session_hashes(db, id))
  use tables <- result.try(schema_sql.table_names(db: db))
  use _ <- result.try(case list.contains(tables, "session_family") {
    True -> family.changed_in(db, id)
    False -> Ok(Nil)
  })
  use cell_hashes <- result.try(case list.contains(tables, "cells") {
    True -> cell_storage.session_hashes(db, id)
    False -> Ok([])
  })
  let cleanups = [
    #(
      "shell_command_output",
      shell_commands_sql.delete_session_shell_command_output,
    ),
    #("shell_commands", shell_commands_sql.delete_session_shell_commands),
    #("transcript_calls", conversation_sql.delete_session_transcript_calls),
    #("transcript_traces", conversation_sql.delete_session_transcript_traces),
    #(
      "transcript_quarantine",
      conversation_sql.delete_session_transcript_quarantine,
    ),
    #("transcript", conversation_sql.delete_session_transcript),
    #("submission_events", operations_sql.delete_session_submission_events),
    #(
      "continuation_markers",
      conversation_sql.delete_session_continuation_markers,
    ),
    #("provider_requests", requests_sql.delete_session_provider_requests),
    #("session_extensions", session_configuration_sql.clear_extension_choices),
    #("session_selection", session_configuration_sql.clear_selection_choices),
    #("session_family", family_sql.delete_session_session_family),
    #(
      "session_profile_renames",
      conversation_sql.delete_session_session_profile_renames,
    ),
    #("session_profiles", conversation_sql.delete_session_session_profiles),
    #("session_prompts", conversation_sql.delete_session_session_prompts),
    #("session_personas", session_personas_sql.delete_for_session),
    #("agent_conversations", agent_conversations_sql.forget),
    #(
      "session_side_questions",
      conversation_sql.delete_session_session_side_questions,
    ),
  ]
  use _ <- result.try(
    list.try_each(cleanups, fn(cleanup) {
      let #(table, delete) = cleanup
      case list.contains(tables, table) {
        False -> Ok(Nil)
        True -> delete(db, id)
      }
    }),
  )
  // Cell rows stay until here: deleting them feeds the image reference count
  // released below, in this transaction.
  use _ <- result.try(case list.contains(tables, "cells") {
    True -> cell_storage.delete_session(db, id)
    False -> Ok(Nil)
  })
  use _ <- result.try(list.try_each(cleaners, fn(clean) { clean(db, id) }))
  use _ <- result.try(case list.contains(tables, "moves") {
    True -> {
      use _ <- result.try(moves_sql.delete_session_move_occurrences(
        db:,
        session: id,
      ))
      moves_sql.delete_session_moves(db:, session: id)
    }
    False -> Ok(Nil)
  })
  use _ <- result.try(conversation_sql.delete_session_record(db: db, id: id))
  images.release(db, list.append(hashes, cell_hashes) |> list.unique)
}

/// Trusted agent creation still commits membership with its session row.
pub fn create_child(
  ledger: store.Store,
  info: Info,
  parent: String,
  name: String,
  verifier: String,
  prompts_value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(#(Info, identity.Member), Refusal) {
  use limits <- result.try(family.limits() |> refusal.storage)
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use above <- result.try(
        session_configuration.read_in(db, parent) |> refusal.storage,
      )
      use _ <- result.try(family.open_in(db, parent))
      let child_cwd = case string.trim(info.cwd) {
        "" -> above.workspace
        given -> given
      }
      let info = Info(..info, cwd: child_cwd)
      use _ <- result.try(create_in(db, info) |> refusal.storage)
      use _ <- result.try(
        session_prompts.bind_in(db, info.id, prompts_value, assistant_name)
        |> refusal.storage,
      )
      use member <- result.try(family.link_in(db, info.id, parent, name, limits))
      use _ <- result.try(
        case string.trim(verifier) {
          "" -> Ok(Nil)
          command ->
            family_sql.set_verifier(db: db, verifier: command, session: info.id)
        }
        |> refusal.storage,
      )
      Ok(#(info, member))
    })
  })
}

pub fn create(store: store.Store, info: Info) -> Result(Nil, String) {
  store.query(store, create_in(_, info))
}

/// Make the peer, its origin, and its persona visible before its task is posted.
pub fn create_peer(
  ledger: store.Store,
  info: Info,
  caller: String,
  role: String,
  prompts_value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(create_in(db, info))
      use _ <- result.try(session_prompts.bind_in(
        db,
        info.id,
        prompts_value,
        assistant_name,
      ))
      conversation_sql.record_peer_origin(
        db:,
        role:,
        caller: Some(caller),
        session: info.id,
      )
    })
  })
}

fn create_in(db: sqlight.Connection, info: Info) -> Result(Nil, String) {
  conversation_sql.create_session(
    db:,
    id: Some(info.id),
    title: info.title,
    cwd: info.cwd,
    provider: Some(info.provider),
    model: info.model,
    protocol: protocol(info.protocol),
    fast: case info.fast {
      True -> 1
      False -> 0
    },
    cyber_access: info.cyber_access,
    last_assistant_at: info.last_assistant_at,
    effort: info.effort,
    tier: info.tier,
    created_at: Some(usage.now()),
    activity_at: Some(usage.now()),
  )
}

pub fn protocol(protocol: types.Protocol) -> String {
  types.protocol_name(protocol)
}

/// Whether the session's title is a name the model chose, which later
/// messages leave alone.
pub fn title_by_model_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Bool, String) {
  use rows <- result.try(conversation_sql.title_by_model_in(db:, id:))
  list.first(rows)
  |> result.replace_error("session not found")
  |> result.map(fn(value) { value != 0 })
}

pub fn title(text: String) -> String {
  case excerpt(text, 80) {
    "" -> "new session"
    clean -> clean
  }
}

/// One line of display-safe text: control and invisible characters become
/// spaces, runs of whitespace collapse, and anything past `limit` graphemes is
/// cut with an ellipsis.
fn excerpt(text: String, limit: Int) -> String {
  let clean = session_configuration.clean_name(text) |> option.unwrap("")
  case scalars.length(clean) > limit {
    True -> scalars.take(clean, limit - 1) <> "…"
    False -> clean
  }
}

fn has_visible_assistant(inputs: List(types.Input)) -> Bool {
  list.any(inputs, fn(input) {
    option.is_some(events.visible_assistant_text(input))
  })
}

/// Whether one committed input is a row the model itself produced: an
/// assistant message or a replayed provider item, including a tool call. The
/// first such row of a commit is the transcript row that commit links to.
fn is_assistant_row(input: types.Input) -> Bool {
  case input {
    types.Replay(_) | types.Assistant(_) -> True
    _ -> False
  }
}

/// The newest message a person wrote, among rows with their kinds. Notes are
/// the daemon talking and mail comes from other agents or outside, so neither
/// names a session. A skill activation reads as the command the person typed,
/// not the prompt it submitted. A row with no kind is what a person said.
pub fn latest_user(
  rows: List(#(types.Input, Option(transcript.Kind))),
) -> Option(String) {
  conversation_transcript.latest_user(rows)
}

/// A stored row kind; a row with none, or one this daemon did not write, has
/// none.
pub fn parse_saved_kind(text: Option(String)) -> Option(transcript.Kind) {
  conversation_transcript.parse_saved_kind(text)
}

/// The title `latest_user` suggests: its text, or the default title.
pub fn title_or_default(user: Option(String)) -> String {
  case user {
    Some(text) -> title(text)
    None -> "new session"
  }
}

pub fn load_entries(
  store: store.Store,
  id: String,
) -> Result(List(transcript.Entry), String) {
  conversation_transcript.load_entries(store, id)
}

/// The entries through seq `upper`, which must be the session's newest row
/// when it was committed: an error when the read ends anywhere else.
pub fn load_entries_through(
  store: store.Store,
  id: String,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  conversation_transcript.load_entries_through(store, id, upper)
}

/// The newest rewrite of the session's rows before seq `cut`: it grows with
/// every change to a stored row there (a move, an image or provider written
/// into it, a quarantine, a truncation), and nothing else changes it.
pub fn prefix_revision(
  store: store.Store,
  session: String,
  cut: Int,
) -> Result(Int, String) {
  store.reading(store, fn(db) {
    conversation_sql.prefix_revision(db:, session:, cut:)
    |> albedo_sqlite.first(missing: "prefix revision")
  })
}

/// Whether an image fit is stored at or after seq `first`. A fit changes the
/// images of every row before it.
pub fn fitted_from(
  store: store.Store,
  session: String,
  first: Int,
) -> Result(Bool, String) {
  store.reading(store, fn(db) {
    conversation_sql.fitted_from(db:, session:, first:)
    |> albedo_sqlite.first(missing: "image fits")
    |> result.map(fn(fitted) { fitted != 0 })
  })
}

/// `load_entries_through` for the rows after seq `after` only.
pub fn load_entries_between(
  store: store.Store,
  id: String,
  after: Int,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  conversation_transcript.load_entries_between(store, id, after, upper)
}

/// The calls no tool result answers, oldest first: the ones a crash cut off.
/// A turn starts only once those are answered, so only the newest turn can
/// hold any: the read goes back from the newest row and stops at a row of an
/// older turn, rather than decoding the whole transcript.
pub fn unanswered_tool_calls(
  ledger: store.Store,
  session: String,
) -> Result(List(types.ToolCall), String) {
  conversation_transcript.unanswered_tool_calls(ledger, session)
}

/// The newest assistant text `run_id` wrote, or None when that turn wrote none.
pub fn last_assistant_text(
  ledger: store.Store,
  session: String,
  run_id: String,
) -> Result(Option(String), String) {
  conversation_transcript.last_assistant_text(ledger, session, run_id)
}

/// What a kernel adopting this session needs to know about its transcript.
pub type Held {
  Held(rows: Bool, tool_results: Bool)
}

pub fn held(ledger: store.Store, session: String) -> Result(Held, String) {
  use boundary <- result.try(history.snapshot(storage.host(ledger), session))
  use <- bool.guard(boundary.upper == 0, Ok(Held(False, False)))
  conversation_transcript.has_tool_results(ledger, session)
  |> result.map(Held(True, _))
}

/// Captured append boundary shared by metadata and range reads.
pub type Snapshot =
  transcript.Snapshot

/// The history's boundary as the writer sees it: inside a run `query_then`
/// queued, right after that run's own commit and before any queued later.
pub fn committed_snapshot(
  ledger: store.Store,
  session: String,
) -> Result(Snapshot, String) {
  store.query(ledger, transcript_rows.snapshot(_, session))
}

/// Read durable entries with their SQLite identities in chronological order.
pub fn load_sources(
  store: store.Store,
  id: String,
) -> Result(List(transcript.SourcedEntry), String) {
  conversation_transcript.load_sources(store, id)
}

/// The calls run `run_id` made that none of its rows answers, oldest first.
/// Results follow their calls, so the run's newest 200 rows hold every call
/// still open. Read on the writer: a salvage reads it in its own write, after
/// the run's commits queued before it.
pub fn unanswered_calls(
  ledger: store.Store,
  session: String,
  run_id: String,
) -> Result(List(types.ToolCall), String) {
  conversation_transcript.unanswered_calls(ledger, session, run_id)
}

pub type Direction {
  Before(position: Int)
  After(position: Int)
}

pub type Range {
  Range(
    snapshot: Snapshot,
    direction: Direction,
    limit: Int,
    continuation_after: Int,
  )
}

pub type TranscriptOwnership {
  TranscriptOwnership(
    position: Int,
    turn_id: Option(String),
    input_id: Option(String),
    display: Option(operations.Display),
    image_fit: Option(transcript.ImageFit),
    letter: Option(mail_value.Letter),
    kind: Option(transcript.Kind),
    speaker: String,
  )
}

pub type Continuation {
  Continuation(
    input_id: String,
    position: Int,
    display: operations.Display,
    timestamp: Option(Int),
    turn_id: Option(String),
    order: Int,
  )
}

/// A committed continuation remains readable after its input receipt expires.
pub fn continuation(
  ledger: store.Store,
  session: String,
  input_id: String,
) -> Result(Option(Continuation), String) {
  store.reading(ledger, fn(db) {
    use rows <- result.map(continuations_sql.continuation_by_operation(
      db:,
      session:,
      operation: input_id,
    ))
    list.first(rows)
    |> option.from_result
    |> option.map(decode_continuation)
  })
}

fn decode_continuation(row: continuations_sql.ContinuationRow) -> Continuation {
  Continuation(
    row.operation_id,
    row.seq,
    operations.decode_display(row.payload),
    row.timestamp,
    row.turn_id,
    row.marker_order,
  )
}

pub type SourcePage {
  SourcePage(
    entries: List(transcript.SourcedEntry),
    ownership: List(TranscriptOwnership),
    shell_commands: List(shell_commands.Command),
    has_more: Bool,
    has_older: Bool,
    has_newer: Bool,
    continuations: List(Continuation),
    more_continuations: Bool,
    traces: List(#(String, json.Json)),
    tools: List(ToolAssociation),
  )
}

pub type ToolAssociation {
  ToolAssociation(
    result_position: Int,
    call_id: String,
    name: String,
    call_position: Int,
    arguments: Option(String),
    arguments_bytes: Int,
    call_index: Int,
    /// The live progress identity recorded with the result; None for rows
    /// written before it was recorded.
    progress_call_id: Option(String),
    title: Option(String),
    failed: Bool,
    started_at: Option(Int),
  )
}

fn tool_associations_in(
  db: sqlight.Connection,
  session: String,
  entries: List(transcript.SourcedEntry),
) -> Result(List(ToolAssociation), String) {
  let wanted =
    list.filter_map(entries, fn(entry) {
      case entry.entry.input {
        types.ToolOutput(call_id, _, _) -> Ok(#(entry.source.seq, call_id))
        _ -> Error(Nil)
      }
    })
  case wanted {
    [] -> Ok([])
    _ -> {
      let wanted =
        json.to_string(
          json.array(wanted, fn(pair) {
            json.preprocessed_array([json.int(pair.0), json.string(pair.1)])
          }),
        )
      use rows <- result.try(conversation_sql.tool_result_associations(
        db:,
        max_inline_bytes: 8192,
        wanted:,
        session:,
      ))
      list.try_map(rows, fn(row) {
        use arguments <- result.try(
          conversation_transcript.decode_tool_arguments(
            row.payload,
            row.call_id,
          ),
        )
        Ok(ToolAssociation(
          row.result_position,
          row.call_id,
          row.name,
          row.call_position,
          arguments,
          row.arguments_bytes,
          row.call_index,
          row.progress_call_id,
          row.tool_title,
          row.failed != 0,
          row.started_at,
        ))
      })
    }
  }
}

fn range_sizes(
  db: sqlight.Connection,
  range: Range,
  page_size: Int,
) -> Result(List(range_sizes_sql.RangeSizeRow), String) {
  let session = range.snapshot.session
  let upper = range.snapshot.upper
  case range.direction {
    Before(boundary) ->
      range_sizes_sql.before(db:, session:, upper:, boundary:, page_size:)
    After(boundary) ->
      range_sizes_sql.after(db:, session:, upper:, boundary:, page_size:)
  }
}

fn range_entries(
  db: sqlight.Connection,
  range: Range,
  page_size: Int,
  read: fn(String) -> Result(String, Nil),
) -> Result(List(#(SourceRow, TranscriptOwnership)), String) {
  let session = range.snapshot.session
  let upper = range.snapshot.upper
  use rows <- result.try(case range.direction {
    Before(boundary) ->
      range_entries_sql.before(db:, session:, upper:, boundary:, page_size:)
    After(boundary) ->
      range_entries_sql.after(db:, session:, upper:, boundary:, page_size:)
  })
  list.try_map(rows, fn(row) {
    use speaker <- result.try(history_speaker(row.speaker_metadata))
    let source =
      codec.stored_source(
        seq: row.seq,
        payload: row.payload,
        timestamp: row.timestamp,
        provider: row.provider,
        thought_ms: row.thought_ms,
        phase: row.phase,
        stamped: row.stamped,
      )
    Ok(#(
      source,
      TranscriptOwnership(
        row.seq,
        row.turn_id,
        row.input_id,
        option.map(row.display, operations.decode_display),
        codec.unpack_fit(row.payload, read) |> option.from_result,
        None,
        parse_saved_kind(row.row_kind),
        speaker,
      ),
    ))
  })
}

fn history_speaker(metadata: Option(String)) -> Result(String, String) {
  case metadata {
    None -> Ok("albedo")
    Some(raw) ->
      session_prompts.historical_name(raw)
      |> result.map(fn(name) { option.unwrap(name, "albedo") })
  }
}

/// Read the visible text attributable to a human submission or assistant
/// reply. Page bounds include rows with no eligible text.
pub fn conversation_page(
  db: sqlight.Connection,
  snapshot: transcript.Snapshot,
  after: Int,
  limit: Int,
) -> Result(conversation_text.Page, String) {
  conversation_transcript.conversation_page(db, snapshot, after, limit)
}

/// Read a bounded chronological page through a captured append boundary.
/// Later commits cannot leak into a reset assembled from that snapshot.
pub fn read_range(
  ledger: store.Store,
  range: Range,
) -> Result(SourcePage, String) {
  let limit =
    int.min(conversation_transcript.history_page_rows, int.max(1, range.limit))
  let handle = storage.host(ledger)
  store.snapshot(ledger, fn(db) {
    let read = fn(hash) { image_store.read_in(handle, db, hash) }
    // Only integer metadata crosses the first query; large packed arguments,
    // results, and durable display bodies cannot multiply by the row limit.
    use sizes <- result.try(range_sizes(db, range, limit + 1))
    let admitted =
      conversation_transcript.history_prefix(
        list.take(sizes, limit),
        fn(row) { row.bytes },
        0,
        0,
      )
    let more_entries = list.length(sizes) > admitted
    use rows <- result.try(range_entries(db, range, admitted, read))
    use letters <- result.try(mail.history_in(
      db,
      range.snapshot.session,
      mail_input_ids(rows),
    ))
    let rows =
      list.map(rows, fn(row) {
        let letter =
          list.find(letters, fn(letter) { Some(letter.id) == row.1.input_id })
          |> option.from_result
        #(row.0, TranscriptOwnership(..row.1, letter: letter))
      })
    let selected = chronological_rows(rows, range.direction)
    use entries <- result.try(
      list.try_map(selected, fn(row) {
        codec.sourced_entry(range.snapshot.session, row.0, read)
      }),
    )
    let cell_ids = conversation_transcript.trace_cell_ids(entries)
    use traces <- result.try(traces_in(db, range.snapshot.session, cell_ids))
    use tools <- result.try(tool_associations_in(
      db,
      range.snapshot.session,
      entries,
    ))
    let #(lower, upper) = continuation_bounds(selected, range, more_entries)
    let session = range.snapshot.session
    let marker_after = range.continuation_after
    let marker_upper = range.snapshot.continuation_upper
    use continuation_sizes <- result.try(conversation_sql.continuation_sizes(
      db:,
      session:,
      lower:,
      upper:,
      marker_after:,
      marker_upper:,
      limit: conversation_transcript.history_page_rows + 1,
    ))
    let admitted_continuations =
      conversation_transcript.history_prefix(
        list.take(continuation_sizes, conversation_transcript.history_page_rows),
        fn(row) { row.bytes },
        0,
        0,
      )
    use continuations <- result.try(
      continuations_sql.continuation_page(
        db:,
        session:,
        lower:,
        upper:,
        marker_after:,
        marker_upper:,
        page_size: admitted_continuations,
      )
      |> result.map(list.map(_, decode_continuation)),
    )
    use directions <- result.try(page_directions(db, selected, range))
    use shell_records <- result.try(shell_commands.history_in(
      db,
      range.snapshot.session,
      list.first(entries)
        |> result.map(fn(e) { e.source.seq })
        |> result.unwrap(0),
      list.last(entries)
        |> result.map(fn(e) { e.source.seq })
        |> result.unwrap(0),
    ))
    Ok(SourcePage(
      entries,
      list.map(selected, fn(row) { row.1 }),
      shell_records,
      more_entries,
      directions.0,
      directions.1,
      list.take(continuations, conversation_transcript.history_page_rows),
      list.length(continuation_sizes) > admitted_continuations,
      traces,
      tools,
    ))
  })
}

fn chronological_rows(
  rows: List(#(SourceRow, TranscriptOwnership)),
  direction: Direction,
) -> List(#(SourceRow, TranscriptOwnership)) {
  case direction {
    Before(_) -> list.reverse(rows)
    After(_) -> rows
  }
}

fn mail_input_ids(
  rows: List(#(SourceRow, TranscriptOwnership)),
) -> List(String) {
  list.filter_map(rows, fn(row) {
    case row.1.display {
      Some(display)
        if display.source == operations.DisplayMail
        || display.source == operations.DisplayWebhook
        || display.source == operations.DisplayEvent
      -> option.to_result(row.1.input_id, Nil)
      _ -> Error(Nil)
    }
  })
}

fn continuation_bounds(
  selected: List(#(SourceRow, TranscriptOwnership)),
  range: Range,
  more_entries: Bool,
) -> #(Int, Int) {
  let lower = case selected, range.direction, more_entries {
    [first, ..], Before(_), True -> first.0.0
    [_, ..], Before(_), False -> 0
    [_, ..], After(position), _ -> int.max(0, position)
    [], After(position), _ -> int.max(0, position)
    [], Before(_), _ -> 0
  }
  let upper = case list.last(selected) {
    Ok(last) -> last.0.0
    Error(_) ->
      case range.direction {
        Before(position) -> int.min(range.snapshot.upper, position - 1)
        After(_) -> range.snapshot.upper
      }
  }
  #(lower, upper)
}

fn page_directions(
  db: sqlight.Connection,
  selected: List(#(SourceRow, TranscriptOwnership)),
  range: Range,
) -> Result(#(Bool, Bool), String) {
  case selected {
    [] -> Ok(#(False, False))
    [first, ..rest] -> {
      let last = list.last(rest) |> result.unwrap(first)
      conversation_sql.history_page_directions(
        db: db,
        session: range.snapshot.session,
        first_seq: first.0.0,
        snapshot_upper: range.snapshot.upper,
        last_seq: last.0.0,
      )
      |> result.map(
        list.map(_, fn(row) {
          let older = row.older != 0
          let newer = row.newer != 0
          #(older, newer)
        }),
      )
      |> albedo_sqlite.first(missing: "history navigation unavailable")
    }
  }
}

/// The session's newest transcript sequence, or 0 when it has none.
pub fn load(
  store: store.Store,
  id: String,
) -> Result(List(types.Input), String) {
  load_entries(store, id)
  |> result.map(fn(entries) { list.map(entries, fn(entry) { entry.input }) })
}

/// A prompt prefix a live session keeps while it is cached: the system
/// instructions and extension context blocks included in the system prompt.
pub type PinnedPrompt {
  PinnedPrompt(instructions: String, context: List(context_block.ContextBlock))
}

/// What a capability notice does to the prompt the session sends.
pub type PinChange {
  /// Keep sending this one, with its compaction baseline. An existing pin wins
  /// across subsequent reloads.
  Pin(prompt: PinnedPrompt, head: Int)
  /// Send the known prompt from the next request on.
  Release
  /// `Release`, unless the provider may still hold the old prompt at `now`.
  ReleaseIfCold(now: Int)
}

/// Atomically append a capability notice to history, save the prompt it tells
/// the model about with its tools' hash, and pin or release the old one.
/// Answers the notice's time, or `None` when the old prompt was still warm and
/// nothing changed: a side question may have sent it since the caller looked.
pub fn append_capability_update(
  store: store.Store,
  id: String,
  pin: PinChange,
  known: #(PinnedPrompt, String),
  update: #(types.Input, transcript.Kind),
) -> Result(Option(Int), String) {
  let timestamp = usage.now()
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use warm <- result.try(case pin {
        ReleaseIfCold(now) -> prompt_warm_in(db, id, now)
        Pin(..) | Release -> Ok(False)
      })
      use <- bool.guard(when: warm, return: Ok(None))
      use _ <- result.try(case pin {
        Pin(pinned, head) ->
          conversation_sql.append_capability_update(
            db: db,
            session: id,
            instructions: pinned.instructions,
            context: context_block.pack(pinned.context),
            head: Some(head),
          )
        Release | ReleaseIfCold(_) -> clear_prompt_pin_in(db, id)
      })
      use _ <- result.try(remember_prompt_in(db, id, known.0, known.1))
      use position <- result.try(
        conversation_sql.insert_capability_update_entry(
          db: db,
          session: id,
          payload: codec.pack(update.0),
          timestamp: Some(timestamp),
          row_kind: Some(transcript.kind_json(update.1)),
        )
        |> albedo_sqlite.first(missing: "capability update was not committed"),
      )
      index_entry_in(db, id, position, update.0, Some(update.1))
      |> result.replace(Some(timestamp))
    })
  })
}

/// The session's pinned prompt, if a capability change left one. A pin whose
/// context cannot be decoded is ignored, so the session uses its current prompt.
pub fn prompt_pin(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, Int)), String) {
  store.snapshot(store, fn(db) {
    use rows <- result.try(
      conversation_sql.prompt_pin(db: db, id: id)
      |> result.map(
        list.map(_, fn(row) {
          let instructions = row.instructions
          let context = row.context
          let head = row.head
          #(instructions, context, head)
        }),
      ),
    )
    case rows {
      [#(Some(instructions), Some(context), head)] ->
        Ok(
          context_block.unpack(context)
          |> result.map(fn(context) {
            #(PinnedPrompt(instructions, context), head)
          })
          |> option.from_result,
        )
      [_] -> Ok(None)
      _ -> Error("session not found")
    }
  })
}

/// Release the pin. The next request sends another prompt, so how long the old
/// one may stay cached no longer matters. `adopted`, when given, is that prompt
/// and its tools' hash, saved as the known one.
pub fn release_prompt_pin(
  store: store.Store,
  id: String,
  adopted: Option(#(PinnedPrompt, String)),
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(clear_prompt_pin_in(db, id))
      case adopted {
        Some(#(prompt, tools)) -> remember_prompt_in(db, id, prompt, tools)
        None -> Ok(Nil)
      }
    })
  })
}

fn clear_prompt_pin_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Nil, String) {
  use _ <- result.try(conversation_sql.clear_prompt_pin(db:, session: id))
  conversation_sql.forget_prompt_warmth(db:, session: id)
}

/// Later than any clock: the prompt went to a provider whose cache has no known
/// end.
pub const warm_for_good = 9_007_199_254_740_991

/// Saves that the provider may hold the session's prompt until `until`. A later
/// time already saved stays.
pub fn extend_prompt_warmth(
  store: store.Store,
  id: String,
  until: Int,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.extend_prompt_warmth(
    db: _,
    until:,
    session: id,
  ))
}

/// Whether the provider may still hold the session's prompt at `now`. True when
/// no request has saved an end.
pub fn prompt_warm(
  store: store.Store,
  id: String,
  now: Int,
) -> Result(Bool, String) {
  store.reading(store, prompt_warm_in(_, id, now))
}

fn prompt_warm_in(
  db: sqlight.Connection,
  id: String,
  now: Int,
) -> Result(Bool, String) {
  use until <- result.map(
    conversation_sql.prompt_warm_until(db:, session: id)
    |> albedo_sqlite.optional_first,
  )
  case option.flatten(until) {
    Some(until) -> now < until
    None -> True
  }
}

/// The prompt the model last knew the session by, sent or announced in a
/// capability note, and a hash of the tools offered beside it. A prompt
/// prepared afresh after a restart or an unload is compared against it.
pub fn known_prompt(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, String)), String) {
  store.reading(store, known_prompt_in(_, id))
}

pub fn known_prompt_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(#(PinnedPrompt, String)), String) {
  use rows <- result.map(conversation_sql.known_prompt(db:, session: id))
  case rows {
    [row] ->
      context_block.unpack(row.context)
      |> result.map(fn(context) {
        #(PinnedPrompt(row.instructions, context), row.tools)
      })
      |> option.from_result
    _ -> None
  }
}

/// Saves the known prompt; an unchanged one writes nothing.
pub fn remember_prompt(
  store: store.Store,
  id: String,
  prompt: PinnedPrompt,
  tools: String,
) -> Result(Nil, String) {
  store.writing(store, remember_prompt_in(_, id, prompt, tools))
}

fn remember_prompt_in(
  db: sqlight.Connection,
  id: String,
  prompt: PinnedPrompt,
  tools: String,
) -> Result(Nil, String) {
  conversation_sql.remember_prompt(
    db:,
    id: Some(id),
    instructions: prompt.instructions,
    context: context_block.pack(prompt.context),
    tools: Some(tools),
  )
}

/// How many original inputs the session's last prepared request had
/// compaction stand in for: the baseline a pin made after a restart starts at.
pub fn prepared_head(
  store: store.Store,
  id: String,
) -> Result(Option(Int), String) {
  store.reading(store, fn(connection) {
    conversation_sql.prepared_head(db: connection, id: id)
  })
  |> albedo_sqlite.optional_first
}

pub fn save_prepared_head(
  store: store.Store,
  id: String,
  head: Int,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.save_prepared_head(
    db: _,
    prepared_head: Some(head),
    id: id,
  ))
}

/// Who asked for a queued change: the person, or the session of an agent.
pub type Asker {
  Person
  Agent(session: String)
}

pub type Asked(value) {
  Asked(by: Asker, value: value)
}

/// What changes at a session's next request. A field nobody asked for stays
/// as the session has it then.
pub type PendingSwitch {
  PendingSwitch(
    /// The profile and the model.
    model: Option(Asked(#(String, String))),
    effort: Option(Asked(Option(String))),
    tier: Option(Asked(Option(String))),
  )
}

pub const no_switch = PendingSwitch(None, None, None)

/// Returns the change queued for `id`, if one is stored.
pub fn pending_switch(
  store: store.Store,
  id: String,
) -> Result(Option(PendingSwitch), String) {
  store.reading(store, fn(connection) {
    conversation_sql.pending_switch(db: connection, id: id)
    |> result.map(
      list.map(_, fn(row) {
        PendingSwitch(
          model: case row.provider, row.model {
            Some(provider), Some(model) -> asked(row.caller, #(provider, model))
            _, _ -> None
          },
          effort: asked(row.effort_caller, row.effort),
          tier: asked(row.tier_caller, row.tier),
        )
      }),
    )
  })
  |> albedo_sqlite.optional_first
}

fn asked(caller: Option(String), value: value) -> Option(Asked(value)) {
  option.map(caller, fn(caller) {
    case caller {
      "person" -> Asked(Person, value)
      session -> Asked(Agent(session), value)
    }
  })
}

fn caller(asked: Option(Asked(value))) -> Option(String) {
  option.map(asked, fn(asked) {
    case asked.by {
      Person -> "person"
      Agent(session) -> session
    }
  })
}

/// Stores the change queued for `id`, replacing the one before it.
pub fn save_pending_switch(
  store: store.Store,
  id: String,
  pending: PendingSwitch,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.save_pending_switch(
    db: _,
    pending_switch_caller: caller(pending.model),
    pending_switch_provider: option.map(pending.model, fn(model) {
      model.value.0
    }),
    pending_switch_model: option.map(pending.model, fn(model) { model.value.1 }),
    pending_switch_effort_caller: caller(pending.effort),
    pending_switch_effort: option.then(pending.effort, fn(effort) {
      effort.value
    }),
    pending_switch_tier_caller: caller(pending.tier),
    pending_switch_tier: option.then(pending.tier, fn(tier) { tier.value }),
    id: id,
  ))
}

/// Clears the change queued for `id`.
pub fn clear_pending_switch(
  store: store.Store,
  id: String,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.clear_pending_switch(db: _, id: id))
}

/// Entries from a completed response, with provider phase overriding the fallback.
pub fn response_entries(
  inputs: List(types.Input),
  timestamp: Option(Int),
  provider: Option(String),
  thought_ms: Option(Int),
  phase: Option(String),
) -> List(transcript.Entry) {
  let #(_, entries) =
    list.map_fold(inputs, thought_ms, fn(thought_ms, input) {
      let entry = transcript.Entry(
        input,
        timestamp,
        provider,
        _,
        None,
        events.assistant_phase(input, phase),
        True,
      )
      case input {
        types.Replay(item) if thought_ms != None ->
          case events.thinking_text(item) {
            "" -> #(thought_ms, entry(None))
            _ -> #(None, entry(thought_ms))
          }
        _ -> #(thought_ms, entry(None))
      }
    })
  entries
}

/// Append and index a user row in the caller's transaction, returning its sequence.
pub fn append_note_in(
  db: sqlight.Connection,
  id: String,
  input: types.Input,
  kind: transcript.Kind,
  timestamp: Int,
  provider: String,
) -> Result(Int, String) {
  use position <- result.try(
    conversation_sql.append_note_in(
      db:,
      session: id,
      payload: codec.pack(input),
      timestamp: Some(timestamp),
      provider: Some(provider),
      row_kind: Some(transcript.kind_json(kind)),
    )
    |> albedo_sqlite.first(missing: "note sequence"),
  )
  index_entry_in(db, id, position, input, Some(kind))
  |> result.replace(position)
}

/// A response started for this exact request. Only attached pending shell rows
/// whose persisted user text was in that request can change delivery state.
/// Comparing the persisted row also handles forked resource URLs and compaction.
pub fn acknowledge_shells(
  ledger: store.Store,
  session: String,
  texts: List(String),
) -> Result(List(shell_commands.Command), String) {
  case texts {
    [] -> Ok([])
    _ -> {
      let sent = set.from_list(texts)
      store.query(ledger, fn(db) {
        store.transaction(db, fn() { acknowledge_shells_in(db, session, sent) })
      })
    }
  }
}

fn acknowledge_shells_in(
  db: sqlight.Connection,
  session: String,
  sent: set.Set(String),
) -> Result(List(shell_commands.Command), String) {
  use pending <- result.try(
    conversation_sql.acknowledge_shells(db: db, session: session)
    |> result.map(
      list.map(_, fn(row) {
        let id = row.id
        let payload = row.payload
        #(id, payload)
      }),
    ),
  )
  pending
  |> list.filter_map(fn(row) {
    case codec.unpack(row.1, unread) {
      Ok(types.User(text)) ->
        case set.contains(sent, text) {
          True -> Ok(row.0)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
  |> list.try_map(fn(id) { shell_commands.mark_delivered_in(db, session, id) })
}

/// The receipts of the session's attached shell commands that no response has
/// started for: each as a request carries it, and as the transcript stores it.
pub fn pending_shell_receipts(
  ledger: store.Store,
  session: String,
) -> Result(List(#(String, String)), String) {
  use rows <- result.map(
    store.reading(ledger, fn(connection) {
      conversation_sql.pending_shell_receipts(db: connection, session: session)
      |> result.map(
        list.map(_, fn(row) {
          let payload = row.payload
          let timestamp = row.timestamp
          let stamped = row.stamped != 0
          #(payload, timestamp, stamped)
        }),
      )
    }),
  )
  list.filter_map(rows, fn(row) {
    case codec.unpack(row.0, unread) {
      Ok(types.User(text) as stored) -> {
        let at = case row.2 {
          True -> row.1
          False -> None
        }
        case transcript.stamp(stored, at) {
          types.User(sent) -> Ok(#(sent, text))
          _ -> Error(Nil)
        }
      }
      _ -> Error(Nil)
    }
  })
}

/// A note waiting in the inbox to be attached (row `id`) is written into the
/// transcript while the session rests; the row's delivery commits with it.
/// Answers the note's timestamp.
pub fn commit_note(
  ledger: store.Store,
  session: String,
  id: String,
  text: String,
  kind: transcript.Kind,
  provider: String,
) -> Result(Int, String) {
  let timestamp = usage.now()
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(mail.receive(db, session, [id]))
      append_note_in(db, session, types.User(text), kind, timestamp, provider)
      |> result.replace(timestamp)
    })
  })
}

/// A human command's receipt waiting in the inbox (its row id is the
/// command's) becomes model-visible while the session rests. The outcome
/// reference, transcript row and the row's delivery commit together.
pub fn commit_shell(
  ledger: store.Store,
  session: String,
  id: String,
  provider: String,
) -> Result(shell_commands.Command, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use current <- result.try(shell_commands.read_in(db, session, id))
      use _ <- result.try(mail.receive(db, session, [id]))
      case current.history_seq, current.status {
        Some(_), _ -> Ok(current)
        _, shell_commands.Running -> Error("shell command is still running")
        None, _ -> {
          use seq <- result.try(append_note_in(
            db,
            session,
            types.User(shell_commands.model_text(session, current)),
            transcript.Said(None),
            usage.now(),
            provider,
          ))
          use _ <- result.try(shell_commands_sql.attach_in(
            db: db,
            history_seq: Some(seq),
            session: session,
            id: current.id,
          ))
          shell_commands.read_in(db, session, current.id)
        }
      }
    })
  })
}

/// Atomically appends transcript inputs and returns their shared daemon time.
/// Empty commits still update the session stage and return the operation time.
pub fn commit(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
) -> Result(Int, String) {
  commit_from(store, id, inputs, stage, None)
}

/// Appends inputs with the provider that produced or accepted them. Provider
/// provenance lets model preparation distinguish lossless replay from transfer.
pub fn commit_from(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
) -> Result(Int, String) {
  commit_with_letters(
    store,
    id,
    inputs,
    stage,
    provider,
    None,
    [],
    [],
    [],
    None,
    None,
    [],
    no_follow,
  )
  |> result.map(fn(committed) { committed.0 })
}

/// Appends notes (see `transcript.note_row`) as user rows and answers their
/// shared daemon time.
pub fn commit_notes(
  store: store.Store,
  id: String,
  notes: List(#(types.Input, transcript.Kind)),
  stage: Stage,
) -> Result(Int, String) {
  commit_with_letters(
    store,
    id,
    list.map(notes, fn(note) { note.0 }),
    stage,
    None,
    None,
    [],
    [],
    [],
    None,
    None,
    [],
    Follow(
      ..no_follow,
      kinds: list.index_map(notes, fn(note, offset) { #(offset, note.1) }),
    ),
  )
  |> result.map(fn(committed) { committed.0 })
}

pub type ToolIdentity {
  ToolIdentity(progress_id: String, title: Option(String), failed: Bool)
}

/// What a model response's commit also saves in its transaction: the seq of
/// its first assistant row on the provider request row that produced it, and
/// the session's latest usage. One commit, so one sync, per model response.
/// Its rows link to `request` as the call that produced them, and the rows
/// at `sent` that no call had sent before link to it as their first sender:
/// what a row costs is read from those calls' reported usage.
pub type Follow {
  Follow(
    request: Option(Int),
    usage: Option(usage.Metadata),
    phase: Option(String),
    sent: List(Int),
    /// What the user rows among the inputs are, by their offset. A user
    /// row with no entry here is what a person said.
    kinds: List(#(Int, transcript.Kind)),
  )
}

pub const no_follow = Follow(None, None, None, [], [])

/// Appends a model response's inputs; `thought_ms`, how long the model
/// thought before it, is kept on the first that shows the thinking. Answers
/// the shared daemon time and the seq of the response's first assistant row,
/// so a recorded provider call can link to the transcript row it produced;
/// tool identity instead links the result row and commits its metadata in
/// the same transaction. Other commits without assistant rows link nothing.
pub fn commit_response(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
  thought_ms: Option(Int),
  run_id: String,
  tool: Option(ToolIdentity),
  follow: Follow,
) -> Result(#(Int, List(transcript.Entry)), String) {
  commit_with_letters(
    store,
    id,
    inputs,
    stage,
    provider,
    thought_ms,
    [],
    [],
    [],
    Some(#(run_id, None)),
    tool,
    [],
    follow,
  )
  |> result.map(fn(committed) { #(committed.0, committed.2) })
}

/// Input consumption and turn membership commit with the model input.
pub fn commit_operations(
  ledger: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
  letters: List(String),
  commits: List(operations.Commit),
  shells: List(#(Int, String)),
  kinds: List(#(Int, transcript.Kind)),
  turn_id: String,
  workspace: String,
  tool_outcomes: List(#(String, Bool)),
) -> Result(#(Int, List(transcript.Entry)), String) {
  commit_with_letters(
    ledger,
    id,
    inputs,
    stage,
    provider,
    None,
    letters,
    commits,
    shells,
    Some(#(turn_id, Some(workspace))),
    None,
    tool_outcomes,
    Follow(..no_follow, kinds:),
  )
  |> result.map(fn(committed) { #(committed.0, committed.2) })
}

fn commit_with_letters(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
  thought_ms: Option(Int),
  letters: List(String),
  commits: List(operations.Commit),
  shells: List(#(Int, String)),
  turn: Option(#(String, Option(String))),
  tool: Option(ToolIdentity),
  tool_outcomes: List(#(String, Bool)),
  follow: Follow,
) -> Result(#(Int, Option(Int), List(transcript.Entry)), String) {
  let timestamp = usage.now()
  let turn_id = option.map(turn, fn(value) { value.0 })
  let read = image_store.reader(storage.host(store))
  let titled_inputs = title_candidates(inputs, shells, follow)
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(case turn {
        None -> Ok(Nil)
        Some(#(run, workspace)) ->
          operations.begin_turn_in(db, id, run, timestamp, workspace)
      })
      use _ <- result.try(mail.receive(db, id, letters))
      use previous_seq <- result.try(
        conversation_sql.commit_with_letters(db: db)
        |> albedo_sqlite.first(missing: "transcript boundary"),
      )
      let advances_assistant = case has_visible_assistant(inputs) {
        True -> 1
        False -> 0
      }
      // The first assistant row of the commit, so a caller that recorded the
      // provider call behind it can link to the transcript row it produced.
      use #(linked, entries) <- result.try(write_response_entries(
        db,
        id,
        inputs,
        timestamp,
        provider,
        thought_ms,
        follow,
        read,
        tool,
        tool_outcomes,
        turn_id,
      ))
      use seq <- result.try(
        conversation_sql.transcript_head(db: db, session: id)
        |> albedo_sqlite.first(missing: "committed input sequence"),
      )
      use _ <- result.try(operations.committed(
        db,
        id,
        commits,
        previous_seq + 1,
        seq,
        turn_id,
      ))
      use _ <- result.try(
        list.try_each(shells, fn(shell) {
          shell_commands.attach_in(db, id, shell.1, previous_seq + 1 + shell.0)
        }),
      )
      use moves <- result.try(settle_results_in(db, id, inputs))
      let entries = remap_entries(entries, moves)
      let linked = option.map(linked, remap_seq(moves, _))
      // COALESCE keeps the old title when no new user message suggests one,
      // and a title the model chose is kept whatever the person says next.
      let stage = session_info.stage_name(stage)
      let activity_at = Some(timestamp)
      let advance = Some(advances_assistant)
      use _ <- result.try(conversation_sql.update_turn_activity(
        db:,
        id:,
        stage:,
        title: option.map(latest_user(titled_inputs), title),
        activity_at:,
        advance:,
      ))
      use _ <- result.try(record_commit_followup(
        db,
        id,
        follow,
        linked,
        turn_id,
      ))
      Ok(#(linked, entries))
    })
    |> result.map(fn(committed) { #(timestamp, committed.0, committed.1) })
  })
}

fn title_candidates(
  inputs: List(types.Input),
  shells: List(#(Int, String)),
  follow: Follow,
) -> List(#(types.Input, Option(transcript.Kind))) {
  let shell_offsets = set.from_list(list.map(shells, fn(shell) { shell.0 }))

  inputs
  |> list.index_map(fn(input, index) { #(input, index) })
  |> list.filter_map(fn(indexed) {
    case set.contains(shell_offsets, indexed.1) {
      True -> Error(Nil)
      False -> Ok(#(indexed.0, row_kind(indexed.0, follow.kinds, indexed.1)))
    }
  })
}

fn record_commit_followup(
  db: sqlight.Connection,
  id: String,
  follow: Follow,
  linked: Option(Int),
  turn_id: Option(String),
) -> Result(Nil, String) {
  use _ <- result.try(case follow.request, linked {
    Some(row), Some(seq) -> requests.attach_in(db, id, row, seq)
    _, _ -> Ok(Nil)
  })
  use _ <- result.try(case follow.request {
    Some(row) -> first_sent_in(db, id, row, follow.sent, turn_id)
    None -> Ok(Nil)
  })
  use _ <- result.try(case follow.usage {
    Some(metadata) -> record_usage_in(db, id, metadata)
    None -> Ok(Nil)
  })
  Ok(Nil)
}

fn write_response_entries(
  db: sqlight.Connection,
  id: String,
  inputs: List(types.Input),
  timestamp: Int,
  provider: Option(String),
  thought_ms: Option(Int),
  follow: Follow,
  read: fn(String) -> Result(String, Nil),
  tool: Option(ToolIdentity),
  tool_outcomes: List(#(String, Bool)),
  turn_id: Option(String),
) -> Result(#(Option(Int), List(transcript.Entry)), String) {
  response_entries(inputs, Some(timestamp), provider, thought_ms, follow.phase)
  |> list.index_map(fn(entry, offset) { #(entry, offset) })
  |> list.try_fold(#(None, []), fn(acc, indexed) {
    let #(linked, written) = acc
    let #(entry, offset) = indexed
    let kind = row_kind(entry.input, follow.kinds, offset)
    use input <- result.try(images.externalize(db, entry.input, read))
    let tool_failed = tool_failure_flag(input, tool, tool_outcomes)
    use position <- result.try(
      conversation_sql.commit_entry(
        db:,
        session: id,
        payload: codec.pack(input),
        timestamp: Some(timestamp),
        provider:,
        thought_ms: entry.thought_ms,
        row_class: Some(transcript.row_class(input)),
        turn_id:,
        progress_call_id: option.map(tool, fn(value) { value.progress_id }),
        tool_title: option.then(tool, fn(value) { value.title }),
        tool_failed:,
        phase: entry.phase,
        produced_by: follow.request,
        row_kind: option.map(kind, transcript.kind_json),
      )
      |> albedo_sqlite.first(missing: "committed row sequence"),
    )
    use _ <- result.try(index_metadata_in(db, id, position, input, kind))
    let saved =
      transcript.Entry(
        ..entry,
        input: input,
        source: Some(transcript.SourceRef(id, position)),
      )
    let linked = case linked, is_assistant_row(input) || tool != None {
      None, True -> Some(position)
      _, _ -> linked
    }
    Ok(#(linked, [saved, ..written]))
  })
  |> result.map(fn(acc) { #(acc.0, list.reverse(acc.1)) })
}

fn tool_failure_flag(
  input: types.Input,
  tool: Option(ToolIdentity),
  tool_outcomes: List(#(String, Bool)),
) -> Option(Int) {
  let failed = case input {
    types.ToolOutput(call_id, _, _) ->
      option.map(tool, fn(value) { value.failed })
      |> option.or(list.key_find(tool_outcomes, call_id) |> option.from_result)
    _ -> None
  }
  option.map(failed, fn(is_failed) {
    case is_failed {
      True -> 1
      False -> 0
    }
  })
}

/// Links to `request` the rows it carried that no earlier call sent: the
/// stored rows at `seqs`, and the rows its own turn committed before it,
/// which the turn's loop holds without their seqs.
fn first_sent_in(
  db: sqlight.Connection,
  session: String,
  request: Int,
  seqs: List(Int),
  turn_id: Option(String),
) -> Result(Nil, String) {
  let positions = json.to_string(json.array(seqs, json.int))
  conversation_sql.link_first_request(
    db:,
    session:,
    request:,
    positions:,
    turn: turn_id,
  )
}

/// The kind of the user row at `offset`: the one its committer named, else
/// what a person said. Other rows have none.
fn row_kind(
  input: types.Input,
  kinds: List(#(Int, transcript.Kind)),
  offset: Int,
) -> Option(transcript.Kind) {
  case input {
    types.User(_) | types.UserImage(_, _) ->
      list.key_find(kinds, offset)
      |> result.unwrap(transcript.Said(None))
      |> Some
    _ -> None
  }
}

fn saved_usage(
  row: conversation_sql.SessionUsageRow,
) -> Result(Option(usage.Metadata), String) {
  let conversation_sql.SessionUsageRow(
    model,
    recorded_at,
    prompt,
    completion,
    cached,
    creation,
    write_5m,
    write_1h,
    reasoning,
    cache,
    missed,
    drifted,
  ) = row
  let cache_loss = usage.loss_from(missed, drifted)
  // A fading that no longer parses only loses the footer's countdown.
  let cache =
    option.then(cache, fn(stored) {
      json.parse(stored, cache_fade.decoder()) |> option.from_result
    })
  case model, recorded_at, prompt, completion {
    None, None, None, None -> Ok(None)
    Some(model), Some(recorded_at), None, None ->
      Ok(
        Some(usage.Metadata(
          model,
          recorded_at,
          None,
          cache,
          None,
          cache_loss,
          None,
        )),
      )
    Some(model), Some(recorded_at), Some(prompt), Some(completion) ->
      Ok(
        Some(usage.Metadata(
          model,
          recorded_at,
          Some(usage.Tokens(
            prompt,
            completion,
            cached,
            creation,
            write_5m,
            write_1h,
            reasoning,
          )),
          cache,
          None,
          cache_loss,
          None,
        )),
      )
    _, _, _, _ -> Error("inconsistent saved usage metadata")
  }
}

pub fn load_usage(
  store: store.Store,
  id: String,
) -> Result(Option(usage.Metadata), String) {
  store.snapshot(store, fn(db) {
    use row <- result.try(
      conversation_sql.session_usage(db:, id:)
      |> albedo_sqlite.first(missing: "session not found"),
    )
    saved_usage(row)
  })
}

/// The total cost of every call that the session made, as the request ledger
/// totalled it, with one total per statement. The rows are the record, and
/// `requests.record` adds each row into this total.
pub fn load_spend(
  store: store.Store,
  id: String,
) -> Result(Option(types.Cost), String) {
  store.snapshot(store, requests.read_spend(_, id, "session not found"))
}

/// An identity switch cannot keep an old system prompt or its cache accounting.
pub fn reset_persona_prompt_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Nil, String) {
  use _ <- result.try(conversation_sql.delete_session_session_prompts(
    db:,
    session: id,
  ))
  use _ <- result.try(conversation_sql.save_prepared_head(
    db:,
    prepared_head: None,
    id:,
  ))
  use _ <- result.try(conversation_sql.forget_prompt_warmth(db:, session: id))
  conversation_sql.clear_usage(db:, id:)
}

pub fn clear_usage(store: store.Store, id: String) -> Result(Nil, String) {
  store.writing(store, conversation_sql.clear_usage(db: _, id: id))
}

pub fn record_usage(
  store: store.Store,
  id: String,
  metadata: usage.Metadata,
) -> Result(Nil, String) {
  store.query(store, record_usage_in(_, id, metadata))
}

fn record_usage_in(
  db: sqlight.Connection,
  id: String,
  metadata: usage.Metadata,
) -> Result(Nil, String) {
  let usage.Metadata(model, recorded_at, tokens, cache, _, cache_loss, _) =
    metadata
  let #(missed, drifted) = usage.loss_tokens(cache_loss)
  let #(prompt, completion, cached, creation, write_5m, write_1h, reasoning) = case
    tokens
  {
    Some(usage.Tokens(
      prompt,
      completion,
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )) -> #(
      Some(prompt),
      Some(completion),
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )
    None -> #(None, None, None, None, None, None, None)
  }
  let cache =
    option.map(cache, fn(fade) { json.to_string(cache_fade.to_json(fade)) })
  conversation_sql.record_usage_in(
    db: db,
    usage_model: Some(model),
    usage_recorded_at: Some(recorded_at),
    usage_prompt_tokens: prompt,
    usage_completion_tokens: completion,
    usage_cached_prompt_tokens: cached,
    usage_cache_creation_tokens: creation,
    usage_cache_write_5m_tokens: write_5m,
    usage_cache_write_1h_tokens: write_1h,
    usage_reasoning_tokens: reasoning,
    usage_cache: cache,
    usage_cache_miss_tokens: missed,
    usage_cache_drift_tokens: drifted,
    id: id,
  )
}

/// For rows read only for their text, inside the store (which a real reader
/// would call back into).
pub fn unread(hash: String) -> Result(String, Nil) {
  conversation_transcript.unread(hash)
}

/// Fork-owned observations survive deletion of the original runtime journal.
pub fn traces_in(
  db: sqlight.Connection,
  session: String,
  ids: List(String),
) -> Result(List(#(String, json.Json)), String) {
  conversation_transcript.traces_in(db, session, ids)
}
