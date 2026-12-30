//// Durable prefix forks and rewinds. These operations never start a session
//// actor; a rewind runs inside the actor of the session it cuts.

import albedo/generated/sql/records/history/conversation/move_map_sql
import albedo/generated/sql/records/history/history_sql
import albedo/generated/sql/records/storage/sessions/agent_conversations_sql
import albedo/platform/refusal.{type Refusal}
import albedo/records/commands/shell_commands
import albedo/records/history/conversation
import albedo/records/history/settlement
import albedo/records/storage/operations
import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_prompts
import albedo/records/storage/sessions/session_rows
import albedo/workspace/worktree
import albedo_clock
import albedo_model as types
import albedo_sdk/follow
import albedo_sdk/message_content as events
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

const incomplete_tool_result = "not executed after branch checkpoint"

// Positions and cell ids accumulate in reverse order. A rewind resumes the
// scan at the cut, keeping the preview and pending calls for both branches.
type Prefix {
  Prefix(
    positions: List(Int),
    latest: Option(#(Int, String)),
    pending: List(String),
    cells: List(String),
    unindexed: Dict(Int, types.Input),
  )
}

fn empty_prefix() -> Prefix {
  Prefix([], None, [], [], dict.new())
}

fn through(prefix: Prefix) -> Int {
  list.first(prefix.positions) |> result.unwrap(0)
}

/// Create a durable, idle session containing exactly the selected prefix plus
/// protocol-completing results for tool calls interrupted by the checkpoint.
/// Runtime, Python, request-strategy, and usage state are intentionally absent.
pub type ForkCreation {
  ForkCreation(
    source_id: String,
    branch_id: String,
    checkpoint: Int,
    creation: conversation.Creation,
    tail: List(types.Input),
  )
}

pub fn fork_identified(
  ledger: store.Store,
  followers: List(follow.Follower),
  request: ForkCreation,
) -> Result(operations.Receipt, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(conversation.creation_available_in(
        db,
        request.branch_id,
      ))
      operations.admit_in(
        db,
        request.creation.request,
        201,
        request.creation.submitted,
        None,
        fn(db) { admit_fork_in(db, followers, request) },
      )
    })
  })
}

fn admit_fork_in(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  request: ForkCreation,
) -> Result(Nil, Refusal) {
  use #(info, _) <- result.try(fork_in(
    db,
    followers,
    request.source_id,
    request.branch_id,
    request.checkpoint,
    empty_prefix(),
  ))
  use _ <- result.try(
    list.try_each(request.tail, fn(input) {
      append_input(
        db,
        request.branch_id,
        info.provider,
        input,
        Some(transcript.Said(None)),
      )
    })
    |> refusal.storage,
  )
  use info <- result.try(
    case
      conversation.latest_user(
        list.map(request.tail, fn(input) {
          #(input, Some(transcript.Said(None)))
        }),
      )
    {
      None -> Ok(info)
      Some(text) -> {
        let title = conversation.title(text)
        use _ <- result.map(history_sql.fork_identified(
          db: db,
          title: title,
          id: request.branch_id,
        ))
        session_info.Info(..info, title: title)
      }
    }
    |> refusal.storage,
  )
  conversation.record_creation_in(
    db,
    request.branch_id,
    conversation.Creation(
      ..request.creation,
      resolved: conversation.resolved_creation(info),
    ),
  )
  |> refusal.storage
}

pub fn fork(
  ledger: store.Store,
  followers: List(follow.Follower),
  source_id: String,
  branch_id: String,
  checkpoint: Int,
) -> Result(conversation.Info, String) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      fork_in(db, followers, source_id, branch_id, checkpoint, empty_prefix())
      |> result.map(fn(fork) { fork.0 })
    })
  })
  |> result.map_error(refusal.explain)
}

/// Copy through `checkpoint`, reusing the rows already scanned in `kept`.
/// Return the new session and the cell ids from the rest of the scan.
fn fork_in(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  source_id: String,
  branch_id: String,
  checkpoint: Int,
  kept: Prefix,
) -> Result(#(conversation.Info, List(String)), Refusal) {
  use _ <- result.try(
    case
      source_id != branch_id
      && checkpoint > 0
      && string.code_unit_size(branch_id) > 0
      && string.code_unit_size(branch_id) <= 200
    {
      True -> Ok(Nil)
      False -> Error(refusal.BranchInvalid)
    },
  )
  use source <- result.try(
    session_rows.read_info(db, source_id) |> refusal.storage,
  )
  use desired <- result.try(
    session_configuration.read_in(db, source_id) |> refusal.storage,
  )
  let source = session_info.Info(..source, cwd: desired.workspace)
  use prefix <- result.try(read_prefix(
    db,
    source_id,
    checkpoint,
    Prefix(..kept, cells: []),
  ))
  use _ <- result.try(case through(prefix) == checkpoint {
    True -> Ok(Nil)
    False -> Error(refusal.CheckpointNotFound)
  })
  let title =
    conversation.title_or_default(
      option.map(prefix.latest, fn(user) { user.1 }),
    )
  let positions = list.reverse(prefix.positions)
  use _ <- result.try(
    insert_session(db, source, branch_id, title) |> refusal.storage,
  )
  use copies <- result.try(
    copy_prefix(db, source_id, branch_id, checkpoint, positions, prefix)
    |> refusal.storage,
  )
  use _ <- result.try(
    copy_traces(db, source_id, branch_id, list.append(kept.cells, prefix.cells))
    |> refusal.storage,
  )
  use _ <- result.try(
    session_prompts.copy_at_in(db, source_id, branch_id, checkpoint)
    |> refusal.storage,
  )
  use _ <- result.try(
    follow.apply(
      followers,
      follow.Context(db, worktree.origins()),
      follow.Forked(source_id, branch_id, checkpoint, positions, copies),
    )
    |> refusal.storage,
  )
  use _ <- result.try(
    copy_selection(db, source_id, branch_id) |> refusal.storage,
  )
  use _ <- result.try(
    append_incomplete_results(db, branch_id, source.provider, prefix.pending)
    |> refusal.storage,
  )
  let info =
    session_info.Info(
      branch_id,
      title,
      source.cwd,
      source.provider,
      source.model,
      source.protocol,
      session_info.Idle,
      None,
      source.effort,
      source.tier,
      source.fast,
      source.cyber_access,
      source.prompts,
      source.assistant_name,
    )
  Ok(#(info, prefix.cells))
}

/// What a rewind leaves: the archived copy of the whole session, and the text
/// of the user message it cut at when a person wrote it.
pub type Rewound {
  Rewound(archive_id: String, input: Option(String))
}

/// Cut `session_id` back to the rows before the user message at `checkpoint`.
/// The whole session is copied first into `archive_id`, an archived session of
/// its own, so nothing is lost; what derives from the removed rows goes with
/// them. A `summary` of the removed rows is added after the cut as a note from
/// origin `rewind`; `expected_last` is the last row it covered, and the rewind
/// is refused when the session has grown past it since.
pub fn rewind(
  ledger: store.Store,
  followers: List(follow.Follower),
  session_id: String,
  archive_id: String,
  checkpoint: Int,
  summary: Option(String),
  expected_last: Option(Int),
) -> Result(Rewound, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      rewind_in(
        db,
        followers,
        session_id,
        archive_id,
        checkpoint,
        summary,
        expected_last,
      )
    })
  })
}

fn rewind_in(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  id: String,
  archive_id: String,
  checkpoint: Int,
  summary: Option(String),
  expected_last: Option(Int),
) -> Result(Rewound, Refusal) {
  use cut <- result.try(read_cut(db, id, checkpoint))
  use last <- result.try(
    history_sql.rewind_in(db: db, session: id)
    |> albedo_sqlite.first(missing: "session has no history")
    |> refusal.storage,
  )
  use _ <- result.try(case expected_last {
    Some(seen) if seen != last -> Error(refusal.HistoryChanged)
    _ -> Ok(Nil)
  })
  use source <- result.try(session_rows.read_info(db, id) |> refusal.storage)
  use kept <- result.try(read_prefix(db, id, checkpoint - 1, empty_prefix()))
  use #(_, tail_cells) <- result.try(fork_in(
    db,
    followers,
    id,
    archive_id,
    last,
    kept,
  ))
  use _ <- result.try(
    history_sql.archive_rewound_session(
      db: db,
      title: conversation.title("rewound: " <> source.title),
      id: archive_id,
    )
    |> refusal.storage,
  )
  let through = through(kept)
  use persona_changed <- result.try(
    session_prompts.rewind_in(db, id, through) |> refusal.storage,
  )
  use _ <- result.try(
    case persona_changed {
      True -> conversation.reset_persona_prompt_in(db, id)
      False -> Ok(Nil)
    }
    |> refusal.storage,
  )
  // No image collection is needed: the archive references every removed image.
  use _ <- result.try(
    remove_tail(db, followers, id, checkpoint, through, tail_cells)
    |> refusal.storage,
  )
  use _ <- result.try(
    conversation.reset_preview_in(
      db,
      id,
      option.map(kept.latest, fn(user) { user.1 }),
      through,
    )
    |> refusal.storage,
  )
  use _ <- result.try(
    append_incomplete_results(db, id, source.provider, kept.pending)
    |> refusal.storage,
  )
  use _ <- result.try(
    case summary {
      Some(text) ->
        append_note(db, id, source.provider, "rewind", rewind_note(text))
      None -> Ok(Nil)
    }
    |> refusal.storage,
  )
  Ok(Rewound(archive_id, cut))
}

/// What the model is told after a rewind that kept a summary.
fn rewind_note(summary: String) -> String {
  "The conversation was rewound to before a message, and what followed it was removed. Files and other state on disk were not rolled back. Summary of the removed part:\n\n"
  <> summary
}

/// The user row a rewind cuts before.
fn read_cut(
  db: sqlight.Connection,
  id: String,
  checkpoint: Int,
) -> Result(Option(String), Refusal) {
  use rows <- result.try(
    history_sql.read_cut(db: db, session: id, position: checkpoint)
    |> refusal.storage,
  )
  case rows {
    [row] -> {
      use input <- result.try(decode_row(row))
      Ok(user_text(row, input))
    }
    _ -> Error(refusal.CheckpointNotFound)
  }
}

/// Delete the rows from `cut` on and everything indexed by their positions.
/// Markers follow the rule a fork applies: one anchored at the last row kept
/// belongs to the input after it, which is gone. Provider request records stay
/// for usage and lose the link to a row that no longer exists. Extensions can
/// check their own fingerprints and follow the cut through `follow.Truncated`.
/// Every declared follower receives the change, including quarantined ones.
fn remove_tail(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  id: String,
  cut: Int,
  through: Int,
  tail_cells: List(String),
) -> Result(Nil, String) {
  use _ <- result.try(history_sql.remove_tail(
    db:,
    session: id,
    cells: json.to_string(json.array(tail_cells, json.string)),
  ))
  let changes = [
    history_sql.detach_shell_commands,
    history_sql.delete_side_questions,
    history_sql.delete_call_index,
    history_sql.delete_quarantine,
    history_sql.delete_submissions,
    history_sql.detach_provider_requests,
    history_sql.delete_transcript,
  ]
  use _ <- result.try(
    list.try_each(changes, fn(change) { change(db, id, cut) }),
  )
  use _ <- result.try(history_sql.delete_continuations_after_cut(
    db: db,
    session: id,
    seq: through,
  ))
  // An agent's conversation still holds the rows this removed, so the next
  // agent turn opens a new one from what is left.
  use _ <- result.try(agent_conversations_sql.forget(db, id))
  follow.apply(
    followers,
    follow.Context(db, worktree.origins()),
    follow.Truncated(id, through),
  )
}

fn decode_row(row: history_sql.TranscriptRow) -> Result(types.Input, Refusal) {
  transcript_codec.unpack(row.payload, unread)
  |> result.replace_error(refusal.Unavailable("invalid saved transcript item"))
}

fn user_text(
  row: history_sql.TranscriptRow,
  input: types.Input,
) -> Option(String) {
  conversation.latest_user([
    #(input, conversation.parse_saved_kind(row.row_kind)),
  ])
}

fn read_prefix(
  db: sqlight.Connection,
  id: String,
  checkpoint: Int,
  prefix: Prefix,
) -> Result(Prefix, Refusal) {
  use rows <- result.try(
    history_sql.read_prefix(
      db:,
      session: id,
      after: through(prefix),
      position: checkpoint,
      limit: 512,
    )
    |> refusal.storage,
  )
  use scanned <- result.try(list.try_fold(rows, prefix, scan_row))
  case rows == [] || through(scanned) == checkpoint {
    True -> Ok(scanned)
    False -> read_prefix(db, id, checkpoint, scanned)
  }
}

fn scan_row(
  prefix: Prefix,
  row: history_sql.TranscriptRow,
) -> Result(Prefix, Refusal) {
  use input <- result.try(decode_row(row))
  let calls = events.calls(input)
  use pending <- result.try(unmatched_calls(input, calls, prefix.pending))
  let latest = case user_text(row, input) {
    Some(text) -> Some(#(row.seq, text))
    None -> prefix.latest
  }
  let cells = case cell_id(input) {
    Ok(id) -> [id, ..prefix.cells]
    Error(_) -> prefix.cells
  }
  let unindexed = case row.calls_indexed == 0 && calls != [] {
    True -> dict.insert(prefix.unindexed, row.seq, input)
    False -> prefix.unindexed
  }
  Ok(Prefix([row.seq, ..prefix.positions], latest, pending, cells, unindexed))
}

fn unmatched_calls(
  input: types.Input,
  calls: List(types.ToolCall),
  pending: List(String),
) -> Result(List(String), Refusal) {
  case input {
    types.Replay(_) ->
      list.try_fold(calls, pending, fn(pending, call) {
        case list.contains(pending, call.id) {
          True ->
            Error(refusal.CheckpointIncomplete(
              "duplicate tool call id before checkpoint",
            ))
          False -> Ok(list.append(pending, [call.id]))
        }
      })
    types.ToolOutput(id, _, _) ->
      case list.contains(pending, id) {
        True -> Ok(list.filter(pending, fn(value) { value != id }))
        False ->
          Error(refusal.CheckpointIncomplete(
            "checkpoint contains a tool result without its call",
          ))
      }
    _ -> Ok(pending)
  }
}

fn insert_session(
  db: sqlight.Connection,
  source: conversation.Info,
  id: String,
  title: String,
) -> Result(Nil, String) {
  history_sql.insert_session(
    db: db,
    id: Some(id),
    title: title,
    cwd: source.cwd,
    provider: Some(source.provider),
    model: source.model,
    protocol: conversation.protocol(source.protocol),
    effort: source.effort,
    tier: source.tier,
    fast: case source.fast {
      True -> 1
      False -> 0
    },
    cyber_access: source.cyber_access,
    created_at: Some(albedo_clock.system_ms()),
    activity_at: Some(albedo_clock.system_ms()),
  )
}

fn copy_prefix(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  positions: List(Int),
  prefix: Prefix,
) -> Result(List(Int), String) {
  use _ <- result.try(history_sql.pool_prefix(db:, source:, checkpoint:))
  use _ <- result.try(history_sql.share_prefix(db:, source:, checkpoint:))
  // The branch has no rename notes. Copy the current provider spelling.
  use _ <- result.try(history_sql.copy_transcript(
    db:,
    branch:,
    source:,
    checkpoint:,
  ))
  use copies <- result.try(history_sql.copy_prefix(db:, session: branch))
  use moves <- result.try(
    list.strict_zip(positions, copies)
    |> result.replace_error("fork transcript copy changed its source row count"),
  )
  use _ <- result.try(copy_metadata(db, source, branch, checkpoint, moves))
  use _ <- result.try(case dict.size(prefix.unindexed) {
    0 -> Ok(Nil)
    _ ->
      list.try_each(moves, fn(pair) {
        case dict.get(prefix.unindexed, pair.0) {
          Error(_) -> Ok(Nil)
          Ok(input) ->
            conversation.index_entry_in(db, branch, pair.1, input, None)
        }
      })
  })
  use _ <- result.try(case prefix.latest {
    None -> Ok(Nil)
    Some(#(seq, text)) -> {
      use pair <- result.try(
        list.find(moves, fn(pair) { pair.0 == seq })
        |> result.replace_error("fork preview position is missing"),
      )
      conversation.reset_preview_in(db, branch, Some(text), pair.1)
    }
  })
  Ok(copies)
}

fn copy_metadata(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  moves: List(#(Int, Int)),
) -> Result(Nil, String) {
  use <- settlement.with_positions(db, moves)
  use _ <- result.try(move_map_sql.copy_calls(db:, source:, branch:))
  use _ <- result.try(move_map_sql.copy_submission_events(db:, source:, branch:))
  // A marker at the checkpoint belongs to the following input.
  use _ <- result.try(move_map_sql.copy_continuation_markers(
    db:,
    source:,
    branch:,
    checkpoint:,
  ))
  use shells <- result.try(move_map_sql.shell_positions(db:, source:))
  list.try_each(shells, fn(row) {
    shell_commands.copy_in(db, source, branch, row.old_seq, row.new_seq)
  })
}

fn copy_traces(
  db: sqlight.Connection,
  source: String,
  branch: String,
  cells: List(String),
) -> Result(Nil, String) {
  cells
  |> list.sized_chunk(128)
  |> list.try_each(fn(batch) {
    use traces <- result.try(conversation.traces_in(db, source, batch))
    let entries =
      list.map(traces, fn(trace) {
        #(trace.0, json.string(json.to_string(types.encode_value(trace.1))))
      })
    history_sql.copy_captured_trace(
      db:,
      branch:,
      traces: json.to_string(json.object(entries)),
    )
  })
}

/// The cell a tool result reports, when it is a cell's.
fn cell_id(input: types.Input) -> Result(String, Nil) {
  case input {
    types.ToolOutput(_, output, _) ->
      json.parse(output, decode.field("cell_id", decode.string, decode.success))
      |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

fn copy_selection(
  db: sqlight.Connection,
  source_id: String,
  branch_id: String,
) -> Result(Nil, String) {
  use _ <- result.try(history_sql.copy_selection(
    db: db,
    param: branch_id,
    session: source_id,
  ))
  history_sql.copy_extension_selection(
    db: db,
    branch: branch_id,
    source: source_id,
  )
}

fn append_incomplete_results(
  db: sqlight.Connection,
  branch_id: String,
  provider: String,
  pending: List(String),
) -> Result(Nil, String) {
  list.try_each(pending, fn(call_id) {
    let saved =
      types.ToolOutput(call_id, incomplete_tool_result, [])
      |> transcript_codec.pack
      |> transcript_codec.store
    history_sql.append_incomplete_results(
      db: db,
      session: branch_id,
      payload: saved.payload,
      raw_bytes: saved.raw_bytes,
      provider: Some(provider),
    )
  })
}

/// A note from the daemon, stored as the user row the model reads.
fn append_note(
  db: sqlight.Connection,
  id: String,
  provider: String,
  origin: String,
  text: String,
) -> Result(Nil, String) {
  let note = transcript.note_row(origin, text)
  append_input(db, id, provider, note.0, Some(note.1))
}

fn append_input(
  db: sqlight.Connection,
  id: String,
  provider: String,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  let saved = transcript_codec.store(transcript_codec.pack(input))
  use row <- result.try(
    history_sql.append_input(
      db: db,
      session: id,
      payload: saved.payload,
      raw_bytes: saved.raw_bytes,
      timestamp: Some(albedo_clock.system_ms()),
      provider: Some(provider),
      row_class: Some(transcript.row_class(input)),
      phase: case input {
        types.Assistant(_) -> Some("final")
        _ -> None
      },
      row_kind: option.map(kind, transcript.kind_json),
    )
    |> albedo_sqlite.first(missing: "history input was not committed"),
  )
  conversation.index_entry_in(db, id, row, input, kind)
}

/// History rows are previews and fork bookkeeping (a fork copies payload bytes,
/// references included); none is sent to a model, so none reads an image.
fn unread(_hash: String) -> Result(String, Nil) {
  Error(Nil)
}
