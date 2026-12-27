//// Transcript projection, provider attribution, and interrupted tool recovery.

import albedo_sdk/session_info

import albedo/agent/context/preparation
import albedo/agent/model_loop/history_prefix
import albedo/observation/active_output
import albedo/observation/context_snapshot
import albedo/observation/events as view
import albedo/records/history/conversation
import albedo/records/history/profile_names
import albedo/records/history/projection as history_projection
import albedo/records/history/source_pages
import albedo/records/history/tool_results
import albedo/records/storage/active_output_store
import albedo/records/storage/images
import albedo/records/turn
import albedo/runtime
import albedo/session/session_state
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model as types
import albedo_sdk/history
import albedo_sdk/message_content
import albedo_sdk/projection
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

/// Count each actual transcript load, including an opening's tail read
/// and any subsequent full read. Settlement and attribution are separate.
fn read_history(
  read: fn() -> Result(List(transcript.Entry), String),
) -> Result(List(transcript.Entry), String) {
  metrics.count(metric.HistoryRead)
  metrics.time(metric.HistoryLoad, read)
  |> result.map_error(fn(reason) {
    metrics.count(metric.HistoryReadFailed)
    reason
  })
}

fn project_history(
  project: fn() -> Result(List(transcript.Entry), String),
) -> Result(List(transcript.Entry), String) {
  metrics.time(metric.HistoryProjection, project)
  |> result.map_error(fn(reason) {
    metrics.count(metric.HistoryProjectionFailed)
    reason
  })
}

fn project_chronological(
  entries: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
) -> Result(List(transcript.Entry), String) {
  use <- project_history
  projection.entries_for_model_chronological(
    entries,
    provider,
    protocol,
    preparation.replay_repair,
  )
}

pub fn projected_for(
  history: Option(List(transcript.Entry)),
  provider: String,
  protocol: types.Protocol,
) -> Result(List(types.Input), String) {
  projected_entries(history, provider, protocol)
  |> result.map(list.map(_, fn(entry) { entry.input }))
}

/// Projected newest-first transcript entries preserving source timestamps.
pub fn projected_entries(
  history: Option(List(transcript.Entry)),
  provider: String,
  protocol: types.Protocol,
) -> Result(List(transcript.Entry), String) {
  case history {
    None -> Error("transcript is not loaded")
    Some(history) -> {
      use <- project_history
      projection.entries_for_model(
        history,
        provider,
        protocol,
        preparation.replay_repair,
      )
    }
  }
}

/// Commit a legacy session's provider before attributing its loaded rows.
pub fn assign_provider(
  state: session_state.State(message),
  provider: String,
) -> Result(session_state.State(message), String) {
  use _ <- result.map(profile_names.assign_session_provider(
    runtime.ledger(state.host),
    state.info.id,
    provider,
  ))
  session_state.State(
    ..state,
    history: option.map(state.history, tag_unknown_provider(_, provider)),
    info: session_info.Info(..state.info, provider:),
  )
}

pub fn tag_unknown_provider(
  entries: List(transcript.Entry),
  provider: String,
) -> List(transcript.Entry) {
  let tagged = list.all(entries, fn(entry) { entry.provider != None })
  case provider {
    _ if tagged -> entries
    "" -> entries
    provider ->
      list.map(entries, fn(entry) {
        case entry.provider {
          Some(_) -> entry
          None -> transcript.Entry(..entry, provider: Some(provider))
        }
      })
  }
}

/// Rows keep the profile name they were written under; the session's notes
/// say which profile renamed since owns them.
fn follow_renames(
  entries: List(transcript.Entry),
  renames: List(profile_names.ProfileRename),
) -> List(transcript.Entry) {
  case renames {
    [] -> entries
    _ ->
      list.map(entries, fn(entry) {
        case entry.provider, entry.source {
          Some(name), Some(source) ->
            transcript.Entry(
              ..entry,
              provider: Some(profile_names.renamed(renames, name, source.seq)),
            )
          _, _ -> entry
        }
      })
  }
}

/// Follows profiles renamed or deleted while this session was loaded: its own
/// provider and the rows it holds in memory. A rename `#(from, to)` with `to`
/// `profile_names.retired` deletes `from`.
pub fn rename_profiles(
  state: session_state.State(message),
  renames: List(#(String, String)),
) -> session_state.State(message) {
  let history =
    option.map(
      state.history,
      list.map(_, fn(entry) {
        transcript.Entry(
          ..entry,
          provider: option.map(entry.provider, row_profile(renames, _)),
        )
      }),
    )
  let provider = case list.key_find(renames, state.info.provider) {
    Ok(to) if to != profile_names.retired -> to
    _ -> state.info.provider
  }
  session_state.State(
    ..state,
    info: session_info.Info(..state.info, provider:),
    history: history,
  )
}

/// The profile a loaded row tagged `name` belongs to after `renames`, as
/// `profile_names.rename_provider` and `retire_provider` note it in storage.
/// A name a rename takes held no profile, so its rows' profile is gone.
pub fn row_profile(renames: List(#(String, String)), name: String) -> String {
  case list.key_find(renames, name) {
    Ok(to) -> to
    Error(Nil) ->
      case list.any(renames, fn(rename) { rename.1 == name }) {
        True -> profile_names.retired
        False -> name
      }
  }
}

/// The calls no result answers, which only the kernel that ran them can
/// recover. A transcript that cannot be read owes none.
pub fn unanswered(state: session_state.State(message)) -> List(types.ToolCall) {
  conversation.unanswered_tool_calls(runtime.ledger(state.host), state.info.id)
  |> result.unwrap([])
}

pub fn recover_pending(
  state: session_state.State(message),
  calls: List(types.ToolCall),
  kernel: runtime.Session,
  images: types.ImageLimits,
) -> List(#(types.Input, Bool)) {
  runtime.recover_all(
    state.host,
    kernel,
    calls,
    images,
    clip_room(state, images),
  )
}

pub fn clip_room(
  state: session_state.State(message),
  limits: types.ImageLimits,
) -> Int {
  let held = case state.history {
    Some(entries) ->
      runtime.clips_held(state.host, limits, carried(state, entries))
    None -> 0
  }
  limits.clip_budget - held
}

fn carried(
  state: session_state.State(message),
  entries: List(transcript.Entry),
) -> List(types.Input) {
  case context_snapshot.retained_clips(state.context, state.info.model) {
    None -> list.map(entries, fn(entry) { entry.input })
    Some(#(prepared_at, kept)) ->
      list.map(entries, fn(entry) {
        case entry.timestamp {
          Some(at) if at >= prepared_at -> entry.input
          _ ->
            types.UserImage(
              "",
              list.filter(shown(entry.input), fn(image) {
                list.contains(kept, types.image_identity(image))
              }),
            )
        }
      })
  }
}

fn shown(input: types.Input) -> List(types.Image) {
  case input {
    types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
    _ -> []
  }
}

/// What a kernel adopting the session learns of a transcript it holds.
pub fn held(history: Option(List(transcript.Entry))) -> conversation.Held {
  case history {
    None | Some([]) -> conversation.Held(False, False)
    Some(entries) ->
      conversation.Held(
        True,
        list.any(entries, fn(entry) {
          case entry.input {
            types.ToolOutput(..) -> True
            _ -> False
          }
        }),
      )
  }
}

pub fn ensure_history(
  state: session_state.State(message),
) -> Result(session_state.State(message), String) {
  case state.history {
    Some(_) -> {
      metrics.count(metric.HistoryHit)
      Ok(state)
    }
    None -> {
      let ledger = runtime.ledger(state.host)
      use entries <- result.try(
        read_history(fn() { conversation.load_entries(ledger, state.info.id) }),
      )
      // Transcripts saved before results were kept beside their calls.
      let #(entries, moves) = tool_results.settle_entries(entries)
      use _ <- result.try(conversation.move_rows(ledger, state.info.id, moves))
      use history <- result.try(attributed(
        ledger,
        state.info.id,
        state.info.provider,
        entries,
      ))
      Ok(session_state.State(..state, history: Some(list.reverse(history))))
    }
  }
}

/// Adoption or a profile switch can reload rows the worker already holds.
pub fn release_to_worker(
  state: session_state.State(message),
) -> session_state.State(message) {
  case turn.running(state.activity) {
    None -> state
    Some(_) -> session_state.State(..state, history: None)
  }
}

/// The plugin has committed its new projection. Clean up before the next
/// provider request, while the session actor serializes transcript writes.
pub fn elide_compacted_images(
  state: session_state.State(message),
) -> session_state.State(message) {
  let elided = case context_snapshot.retained_tool_calls(state.context) {
    Some(calls) ->
      images.elide_evicted(runtime.ledger(state.host), state.info.id, calls)
    None -> Ok(0)
  }
  case elided {
    Ok(0) -> state
    Ok(_) -> session_state.State(..state, history: None)
    Error(error) ->
      session_state.emit(state, view.error("image cleanup skipped: " <> error))
  }
}

/// The projected transcript entries through `upper` with their timestamps.
fn opening_entries(
  ledger: store.Store,
  session: String,
  provider: String,
  protocol: types.Protocol,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  read_history(fn() {
    conversation.load_entries_through(ledger, session, upper)
  })
  |> result.try(fn(entries) {
    // Transcripts saved before results were kept beside their calls.
    let #(entries, moves) = tool_results.settle_entries(entries)
    conversation.move_rows(ledger, session, moves)
    |> result.replace(entries)
  })
  |> result.try(attributed(ledger, session, provider, _))
  |> result.try(project_chronological(_, provider, protocol))
  |> result.map_error(fn(error) { "cannot prepare model history: " <> error })
}

/// What a turn opens on: its history newest first, what stands in for the
/// rows its strategy no longer reads, and the prefix that window is on, for
/// the session to hold for the next turn.
pub type Opening {
  Opening(
    entries: List(transcript.Entry),
    window: Option(history_prefix.Window),
    prefix: Option(history_prefix.Prefix),
  )
}

/// `opening_entries`, reading only the rows from `cut` on when `held` still
/// describes the rows before it, or before an earlier cut that the rows
/// from it on extend it to (`extended`). Otherwise it reads them all, and
/// keeps only their prefix once the rows from `cut` on read alone the same.
pub fn opening(
  ledger: store.Store,
  session: String,
  provider: String,
  protocol: types.Protocol,
  upper: Int,
  cut: Option(Int),
  held: Option(history_prefix.Prefix),
) -> Result(Opening, String) {
  let whole = fn() {
    opening_entries(ledger, session, provider, protocol, upper)
  }
  use cut <- with_cut(cut, fn() {
    whole() |> result.map(Opening(_, None, None))
  })
  use key <- result.try(prefix_key(ledger, session, provider, protocol, cut))
  let tail = fn() {
    tail_entries(ledger, session, provider, protocol, upper, key)
  }
  let windowed = fn(prefix, tail) {
    let read = fn() { whole() |> result.map(list.reverse) }
    Opening(
      history_prefix.history(prefix, tail),
      Some(history_prefix.window(prefix, read)),
      Some(prefix),
    )
  }
  let read_all = fn() {
    use entries <- result.try(whole())
    use alone <- result.map(tail())
    case alone, holdable(entries, alone, key) {
      Some(tail), Some(prefix) -> windowed(prefix, tail)
      _, _ -> Opening(entries, None, None)
    }
  }
  let same_cut =
    option.map(held, fn(prefix) { history_prefix.key(prefix) == key })
    |> option.unwrap(False)
  case held {
    Some(prefix) if same_cut -> {
      use alone <- result.try(tail())
      case alone {
        Some(tail) -> Ok(windowed(prefix, tail))
        None -> read_all()
      }
    }
    Some(prefix) ->
      case extended(ledger, session, provider, protocol, upper, key, prefix) {
        Ok(#(prefix, tail)) -> Ok(windowed(prefix, tail))
        Error(Nil) -> read_all()
      }
    None -> read_all()
  }
}

/// `held`, cut before `key`'s cut, grown to it by the rows between the two,
/// and the entries from `key`'s cut on, newest first. `Error` when `held` is
/// not cut earlier, no longer describes the rows before its cut, the rows
/// from either cut on do not read alone as they do in the whole history, or a
/// read fails.
fn extended(
  ledger: store.Store,
  session: String,
  provider: String,
  protocol: types.Protocol,
  upper: Int,
  key: history_prefix.Key,
  held: history_prefix.Prefix,
) -> Result(#(history_prefix.Prefix, List(transcript.Entry)), Nil) {
  let under = history_prefix.key(held)
  let read_from = fn(key) {
    tail_entries(ledger, session, provider, protocol, upper, key)
    |> result.replace_error(Nil)
    |> result.try(option.to_result(_, Nil))
  }
  use <- bool.guard(when: under.cut >= key.cut, return: Error(Nil))
  use now <- result.try(
    prefix_key(ledger, session, provider, protocol, under.cut)
    |> result.replace_error(Nil),
  )
  use <- bool.guard(when: now != under, return: Error(Nil))
  use read <- result.try(read_from(under))
  use #(piece, rest) <- result.try(history_prefix.split(list.reverse(read), key))
  use alone <- result.try(read_from(key))
  case alone == list.reverse(rest) {
    True -> Ok(#(history_prefix.extended(held, piece), alone))
    False -> Error(Nil)
  }
}

/// What a prefix at `cut` is read under. Every read here is part of
/// preparing the model's history, and fails as one.
fn prefix_key(
  ledger: store.Store,
  session: String,
  provider: String,
  protocol: types.Protocol,
  cut: Int,
) -> Result(history_prefix.Key, String) {
  {
    use renames <- result.try(profile_names.profile_renames(ledger, session))
    use revision <- result.map(conversation.prefix_revision(
      ledger,
      session,
      cut,
    ))
    history_prefix.Key(cut, provider, protocol, renames, revision)
  }
  |> result.map_error(fn(error) { "cannot prepare model history: " <> error })
}

fn with_cut(
  cut: Option(Int),
  without: fn() -> Result(Opening, String),
  with: fn(Int) -> Result(Opening, String),
) -> Result(Opening, String) {
  case cut {
    Some(cut) -> with(cut)
    None -> without()
  }
}

/// The prefix of newest-first `entries` before the key's cut, when the rows
/// from the cut on read `alone` the same as in them.
fn holdable(
  entries: List(transcript.Entry),
  alone: Option(List(transcript.Entry)),
  key: history_prefix.Key,
) -> Option(history_prefix.Prefix) {
  case history_prefix.split(list.reverse(entries), key) {
    Ok(#(prefix, rest)) ->
      case alone == Some(list.reverse(rest)) {
        True -> Some(prefix)
        False -> None
      }
    Error(Nil) -> None
  }
}

/// The projected entries from the key's cut through `upper`, newest first,
/// when they read the same alone as in the whole history: the cut row is a
/// user row, every tool result answers a call before it among them, none
/// waits to be moved beside its call, no image fit among them reaches back
/// past the cut, and the rows before the cut are still as the key read them.
fn tail_entries(
  ledger: store.Store,
  session: String,
  provider: String,
  protocol: types.Protocol,
  upper: Int,
  key: history_prefix.Key,
) -> Result(Option(List(transcript.Entry)), String) {
  let read = {
    use fitted <- result.try(conversation.fitted_from(ledger, session, key.cut))
    use entries <- result.try(
      read_history(fn() {
        conversation.load_entries_between(ledger, session, key.cut - 1, upper)
      }),
    )
    use revision <- result.map(conversation.prefix_revision(
      ledger,
      session,
      key.cut,
    ))
    #(entries, !fitted && revision == key.revision)
  }
  use #(entries, unchanged) <- result.try(
    read
    |> result.map_error(fn(error) { "cannot prepare model history: " <> error }),
  )
  let #(entries, moves) = tool_results.settle_entries(entries)
  case moves, unchanged && starts_turn(entries, key.cut) && answered(entries) {
    [], True ->
      entries
      |> follow_renames(key.renames)
      |> tag_unknown_provider(provider)
      |> project_chronological(provider, protocol)
      |> result.map(Some)
      |> result.map_error(fn(error) {
        "cannot prepare model history: " <> error
      })
    _, _ -> Ok(None)
  }
}

fn starts_turn(entries: List(transcript.Entry), cut: Int) -> Bool {
  case entries {
    [transcript.Entry(input: types.User(_), source: Some(source), ..), ..]
    | [
        transcript.Entry(input: types.UserImage(..), source: Some(source), ..),
        ..
      ] -> source.seq == cut
    _ -> False
  }
}

/// Whether every tool result in chronological `entries` answers a call
/// before it among them.
fn answered(entries: List(transcript.Entry)) -> Bool {
  list.try_fold(entries, set.new(), fn(calls, entry) {
    case entry.input {
      types.ToolOutput(id, _, _) ->
        case set.contains(calls, id) {
          True -> Ok(calls)
          False -> Error(Nil)
        }
      input ->
        message_content.calls(input)
        |> list.fold(calls, fn(calls, call) { set.insert(calls, call.id) })
        |> Ok
    }
  })
  |> result.is_ok
}

/// Chronological `entries`, each under the profile that owns it.
fn attributed(
  ledger: store.Store,
  session: String,
  provider: String,
  entries: List(transcript.Entry),
) -> Result(List(transcript.Entry), String) {
  use renames <- result.map(profile_names.profile_renames(ledger, session))
  entries
  |> follow_renames(renames)
  |> tag_unknown_provider(provider)
}

pub fn commit_shell(
  state: session_state.State(message),
  id: String,
) -> session_state.State(message) {
  case
    conversation.commit_shell(
      runtime.ledger(state.host),
      state.info.id,
      id,
      state.info.provider,
    )
  {
    Error(error) -> session_state.emit(state, view.error(error))
    Ok(committed) ->
      session_state.State(..state, history: None)
      |> session_state.emit(
        view.Message(history_projection.shell_entry(committed, None), []),
      )
      |> session_state.shell_attached(id, Ok(committed))
  }
}

pub fn remember(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
) -> session_state.State(message) {
  remember_response(state, inputs, timestamp, None)
}

/// `remember` for a commit queued behind others: `boundary` is the history
/// as that commit left it, read on the writer, since later commits may have
/// landed by the time the session takes it up.
pub fn remember_committed(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  boundary: conversation.Snapshot,
) -> session_state.State(message) {
  remember_with(state, inputs, timestamp, None, None, Ok(boundary))
}

/// Remembers committed inputs as `conversation.commit_response` wrote them.
pub fn remember_response(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  thought_ms: Option(Int),
) -> session_state.State(message) {
  remember_with(
    state,
    inputs,
    timestamp,
    thought_ms,
    None,
    history.snapshot(storage.host(runtime.ledger(state.host)), state.info.id),
  )
}

/// `remember_response` with the boundary its commit left, read on the writer.
pub fn remember_response_committed(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  thought_ms: Option(Int),
  boundary: conversation.Snapshot,
  phase: Option(String),
) -> session_state.State(message) {
  remember_with(state, inputs, timestamp, thought_ms, phase, Ok(boundary))
}

fn remember_with(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  thought_ms: Option(Int),
  phase: Option(String),
  boundary: Result(conversation.Snapshot, String),
) -> session_state.State(message) {
  let entries =
    conversation.response_entries(
      inputs,
      Some(timestamp),
      Some(state.info.provider),
      thought_ms,
      phase,
    )
  // Committed rows keep their identities in the live cache too, so reconnects
  // recover the same admission metadata before any eviction or restart.
  let entries = case timestamp, inputs {
    0, _ | _, [] -> entries
    _, _ ->
      case boundary {
        Error(_) -> entries
        Ok(transcript.Snapshot(upper: last, ..)) -> {
          let first = last - list.length(entries) + 1
          let #(_, entries) =
            list.map_fold(entries, first, fn(seq, entry) {
              #(
                seq + 1,
                transcript.Entry(
                  ..entry,
                  source: Some(transcript.SourceRef(state.info.id, seq)),
                ),
              )
            })
          entries
        }
      }
  }
  // An unloaded transcript stays unloaded: the entries are already durable and
  // the next load reads them. Starting a list here would pass a transcript of
  // only these entries off as the whole conversation.
  let state = case state.history {
    Some(history) ->
      session_state.State(
        ..state,
        history: Some(settle_recent(
          list.append(list.reverse(entries), history),
          inputs,
        )),
      )
    None -> state
  }
  // A zero timestamp is a candidate projection, not a commit.
  case timestamp, inputs {
    0, _ | _, [] -> state
    _, _ ->
      publish_committed(
        state,
        boundary,
        list.length(entries),
        list.any(inputs, fn(input) {
          case input {
            types.Assistant(_) | types.Replay(_) -> True
            _ -> False
          }
        }),
        list.any(inputs, fn(input) {
          case input {
            types.ToolOutput(_, _, _) -> False
            _ -> True
          }
        }),
      )
  }
}

/// Newest-first `history` with the results in `inputs` settled beside their
/// calls, as `conversation` settles the saved rows: from the oldest of the
/// latest calls they answer.
fn settle_recent(
  history: List(transcript.Entry),
  inputs: List(types.Input),
) -> List(transcript.Entry) {
  let answered = tool_results.answered(inputs)
  case reach(history, answered, 0, 0) {
    0 -> history
    depth -> {
      let #(recent, older) = list.split(history, depth)
      let #(recent, _) = tool_results.settle_entries(list.reverse(recent))
      list.append(list.reverse(recent), older)
    }
  }
}

/// How many newest entries reach back to the latest call of every id found.
fn reach(
  history: List(transcript.Entry),
  ids: List(String),
  depth: Int,
  reached: Int,
) -> Int {
  case ids, history {
    [], _ | _, [] -> reached
    _, [entry, ..rest] -> {
      let found =
        message_content.calls(entry.input)
        |> list.map(fn(call) { call.id })
        |> list.filter(list.contains(ids, _))
      case found {
        [] -> reach(rest, ids, depth + 1, reached)
        _ ->
          reach(
            rest,
            list.filter(ids, fn(id) { !list.contains(found, id) }),
            depth + 1,
            depth + 1,
          )
      }
    }
  }
}

/// Project committed rows through the same native history projection as GET.
/// Only the newly durable range is read; a loaded transcript is never required.
fn publish_committed(
  state: session_state.State(message),
  boundary: Result(conversation.Snapshot, String),
  count: Int,
  replace_live: Bool,
  publish_rows: Bool,
) -> session_state.State(message) {
  let state = session_state.flush_output(state)
  let live = case replace_live {
    True -> active_output.kinds(state.active_output)
    False -> []
  }
  let ids = list.map(live, fn(segment) { segment.0 })
  // This runs only after a durable commit; a failed projection read cannot
  // leave its provisional prefix beside the already committed history.
  let state = case replace_live {
    True ->
      session_state.State(
        ..state,
        active_output: active_output.retire(state.active_output),
      )
    False -> state
  }
  case boundary {
    Error(reason) ->
      session_state.emit(
        state,
        view.Failure(None, view.HistoryPublicationFailed, reason),
      )
    Ok(snapshot) -> {
      let state =
        session_state.State(..state, active_output: case replace_live {
          True ->
            active_output.set_high_water(state.active_output, snapshot.upper)
          False ->
            active_output.refresh_draft(state.active_output, snapshot.upper)
        })
      let state = case publish_rows {
        True ->
          publish_range(state, snapshot, snapshot.upper - count, 0, True, live).0
        False -> state
      }
      session_state.emit(
        state,
        view.Committed(snapshot.upper, ids, replace_live),
      )
    }
  }
}

/// `live` holds the provisional segments not yet claimed by a published
/// entry. Text segment IDs end in output and content indexes, so each
/// assistant entry claims one output item's content segments.
fn publish_range(
  state: session_state.State(message),
  snapshot: conversation.Snapshot,
  after: Int,
  continuation_after: Int,
  include_rows: Bool,
  live: List(#(String, active_output_store.OutputKind)),
) -> #(
  session_state.State(message),
  List(#(String, active_output_store.OutputKind)),
) {
  case
    source_pages.read_range(
      runtime.ledger(state.host),
      source_pages.Range(
        snapshot,
        source_pages.After(after),
        200,
        continuation_after,
      ),
    )
  {
    Error(error) -> #(
      session_state.emit(
        state,
        view.Failure(None, view.HistoryPublicationFailed, error),
      ),
      live,
    )
    Ok(page) ->
      publish_page(
        state,
        snapshot,
        after,
        continuation_after,
        include_rows,
        live,
        page,
      )
  }
}

fn publish_page(
  state: session_state.State(message),
  snapshot: conversation.Snapshot,
  after: Int,
  continuation_after: Int,
  include_rows: Bool,
  live: List(#(String, active_output_store.OutputKind)),
  page: source_pages.SourcePage,
) -> #(
  session_state.State(message),
  List(#(String, active_output_store.OutputKind)),
) {
  let #(state, live) =
    list.fold(history_projection.project(page), #(state, live), fn(acc, entry) {
      case include_rows || entry.kind == "continuation" {
        False -> acc
        True -> publish_entry(acc.0, entry, acc.1)
      }
    })
  let marker =
    list.fold(page.continuations, continuation_after, fn(acc, marker) {
      int.max(acc, marker.order)
    })
  case page.more_continuations, page.has_more {
    True, _ ->
      case marker > continuation_after {
        True -> publish_range(state, snapshot, after, marker, False, live)
        False -> #(
          session_state.emit(
            state,
            view.Failure(
              None,
              view.HistoryPublicationFailed,
              "continuation page made no progress",
            ),
          ),
          live,
        )
      }
    False, True -> {
      let position =
        list.last(page.entries)
        |> result.map(fn(row) { row.source.seq })
        |> result.unwrap(after)
      case position > after {
        True -> publish_range(state, snapshot, position, marker, True, live)
        False -> #(state, live)
      }
    }
    False, False -> #(state, live)
  }
}

fn publish_entry(
  state: session_state.State(message),
  entry: history_projection.Entry,
  live: List(#(String, active_output_store.OutputKind)),
) -> #(
  session_state.State(message),
  List(#(String, active_output_store.OutputKind)),
) {
  let has_text =
    list.any(entry.parts, fn(part) {
      case part {
        history_projection.Text(_, _) -> True
        _ -> False
      }
    })
  let claims = case entry.kind, has_text {
    "assistant", True -> Some(active_output_store.Text)
    "thinking", _ -> Some(active_output_store.Thinking)
    _, _ -> None
  }
  let group =
    list.find(live, fn(segment) { Some(segment.1) == claims })
    |> result.map(fn(segment) {
      segment.0
      |> string.split(":")
      |> list.reverse
      |> list.drop(1)
      |> list.reverse
      |> string.join(":")
    })
  let #(claimed, rest) =
    list.partition(live, fn(segment) {
      Some(segment.1) == claims
      && case group {
        Ok(prefix) -> string.starts_with(segment.0, prefix <> ":")
        Error(_) -> False
      }
    })
  case entry.kind {
    "tool" -> #(state, live)
    _ -> #(
      session_state.emit(
        state,
        view.Message(entry, list.map(claimed, fn(segment) { segment.0 })),
      ),
      rest,
    )
  }
}

/// Read-only projected entries through `upper` preserving source timestamps.
pub fn entries_through(
  ledger: store.Store,
  session: String,
  provider: String,
  protocol: types.Protocol,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  read_history(fn() {
    conversation.load_entries_through(ledger, session, upper)
  })
  |> result.map(fn(entries) { tool_results.settle_entries(entries).0 })
  |> result.try(attributed(ledger, session, provider, _))
  |> result.try(project_chronological(_, provider, protocol))
}
