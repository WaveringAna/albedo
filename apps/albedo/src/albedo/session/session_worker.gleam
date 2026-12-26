//// Worker protocol callbacks (publish, commit, salvage, steering drain, pin,
//// request boundary, process down) plus compaction and tail summary execution.

import albedo/composition/selection
import albedo/context/provider_request
import albedo/history/conversation
import albedo/model_loop/history_prefix
import albedo/model_loop/loop
import albedo/observation/bus
import albedo/observation/events as view
import albedo/refusal.{type Refusal}
import albedo/runtime
import albedo/session/compaction_action
import albedo/session/family
import albedo/session/session_extensions
import albedo/session/session_history
import albedo/session/session_kernel_boot.{type BootMessages}
import albedo/session/session_namespace
import albedo/session/session_progress
import albedo/session/session_prompt
import albedo/session/session_provider
import albedo/session/session_queue
import albedo/session/session_run
import albedo/session/session_salvage
import albedo/session/session_shake
import albedo/session/session_shared.{type Signals}
import albedo/session/session_shell
import albedo/session/session_state.{type State}
import albedo/session/session_submission
import albedo/session/session_switch
import albedo/session/session_turn.{type TurnHooks}
import albedo/session/turn.{type Submission}
import albedo/storage/mail
import albedo/storage/operations
import albedo/usage/usage
import albedo_clock
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

@internal
pub fn handle_publish(
  state: State(message),
  id: String,
  event: view.Event,
  reply: Subject(Bool),
  signals: Signals(message),
) -> actor.Next(State(message), message) {
  use <- bool.lazy_guard(when: !turn.live(state.activity, id), return: fn() {
    session_shared.answer(state, reply, False)
  })
  case event {
    view.ProviderStarted ->
      session_shared.answer(
        session_state.State(
          ..state,
          activity: turn.committed(state.activity, id, session_info.Idle),
        )
          |> session_queue.restart_for_waiting_event
          |> session_state.announce,
        reply,
        True,
      )
    view.Responding -> {
      session_shared.observe(state, extension.Responding, signals)
      session_shared.answer(state, reply, True)
    }
    view.Compacted(observed, evicted, summary) -> {
      let activity = case turn.running(state.activity) {
        Some(
          turn.Run(work: turn.Compaction(action_id, reply, report), ..) as run,
        ) ->
          turn.Running(
            turn.Run(
              ..run,
              work: turn.Compaction(
                action_id,
                reply,
                turn.CompactionReport(
                  ..report,
                  observation: Some(turn.CompactionObservation(
                    observed,
                    evicted,
                    summary,
                  )),
                ),
              ),
            ),
          )
        _ -> state.activity
      }
      session_shared.answer(
        session_state.emit(
          session_state.State(..state, activity: activity),
          event,
        ),
        reply,
        True,
      )
    }
    _ ->
      session_shared.answer(
        session_progress.publish_active(state, event),
        reply,
        True,
      )
  }
}

@internal
pub fn commit_empty_step(
  state: State(message),
  id: String,
  stage: conversation.Stage,
  answer: Subject(Result(List(transcript.Entry), String)),
  ack: Subject(Nil),
) -> actor.Next(State(message), message) {
  // The worker's move to the model after its tools' results saves
  // nothing new: a restart resumes a turn left at Tool or Model alike,
  // so the stage reaches the store with the response's own commit.
  process.send(ack, Nil)
  case turn.owner(state.activity, id) {
    Some(_) -> {
      process.send(answer, Ok([]))
      actor.continue(
        session_state.State(
          ..state,
          activity: turn.committed(state.activity, id, stage),
        ),
      )
    }
    _ -> {
      process.send(answer, Error("stale run"))
      actor.continue(state)
    }
  }
}

@internal
pub fn handle_commit(
  state: State(message),
  id: String,
  inputs: List(types.Input),
  stage: conversation.Stage,
  thought_ms: Option(Int),
  tool: Option(conversation.ToolIdentity),
  follow: conversation.Follow,
  answer: Subject(Result(List(transcript.Entry), String)),
  ack: Subject(Nil),
) -> actor.Next(State(message), message) {
  process.send(ack, Nil)
  case turn.owner(state.activity, id) {
    Some(_) -> {
      // Completed tool results are saved even when cancellation was requested.
      let #(ledger, session, provider) = #(
        runtime.ledger(state.host),
        state.info.id,
        Some(state.info.provider),
      )
      session_state.write_then(
        state,
        session_shared.with_boundary(state, fn() {
          conversation.commit_response(
            ledger,
            session,
            inputs,
            stage,
            provider,
            thought_ms,
            id,
            tool,
            follow,
          )
        }),
        fn(state, written) {
          process.send(answer, result.map(written, fn(written) { written.0.1 }))
          case written {
            Ok(#(#(timestamp, _entries), boundary)) ->
              session_history.remember_response_committed(
                session_state.State(
                  ..state,
                  activity: turn.committed(state.activity, id, stage),
                ),
                inputs,
                timestamp,
                thought_ms,
                boundary,
                follow.phase,
              )
              |> session_shared.remember_usage(follow.usage)
            Error(_) -> state
          }
        },
      )
      |> actor.continue
    }
    _ -> {
      process.send(answer, Error("stale run"))
      actor.continue(state)
    }
  }
}

@internal
pub fn handle_salvage(
  state: State(message),
  id: String,
  note: String,
  answer: Subject(Result(List(transcript.Entry), String)),
  ack: Subject(Nil),
) -> actor.Next(State(message), message) {
  process.send(ack, Nil)
  case turn.owner(state.activity, id) {
    Some(run) if !run.cancelled -> {
      let #(state, write) =
        session_salvage.gather(state, run, session_salvage.CutOff(note))
      session_state.write_then(state, write, fn(state, written) {
        process.send(answer, result.map(written, salvaged_reply))
        session_salvage.remember(state, written |> result.unwrap(None))
      })
      |> actor.continue
    }
    _ -> {
      process.send(answer, Ok([]))
      actor.continue(state)
    }
  }
}

fn salvaged_reply(
  salvaged: Option(session_salvage.Salvaged),
) -> List(transcript.Entry) {
  case salvaged {
    Some(salvaged) -> salvaged.entries
    None -> []
  }
}

/// Takes the rows that join run `id` at this step. `riders` is whether the
/// step takes the rows that never start a turn too: a step with nothing to
/// hand them with leaves them waiting.
@internal
pub fn handle_drain_steering(
  state: State(message),
  id: String,
  riders: Bool,
  answer: Subject(Result(turn.Joined, String)),
  ack: Subject(Nil),
) -> actor.Next(State(message), message) {
  process.send(ack, Nil)
  let exclusive =
    turn.exclusive(state.active_submissions)
    || turn.isolated_event(state.active_submissions) != None
  let joining = case riders {
    True -> turn.steering(_, exclusive)
    False -> turn.steering_starters(_, exclusive)
  }
  let #(state, taken) = case turn.live(state.activity, id) {
    False -> #(state, Error(Nil))
    True ->
      case session_shared.take_queued(state, joining) {
        Ok(queued) -> #(state, Ok(queued))
        // An unreadable inbox steers nothing this step.
        Error(error) -> #(session_state.emit(state, view.error(error)), Ok([]))
      }
  }
  case taken {
    Error(_) -> {
      process.send(answer, Error("cancelled"))
      actor.continue(state)
    }
    Ok([]) -> {
      process.send(answer, Ok(#(0, [])))
      actor.continue(state)
    }
    Ok(queued) -> commit_drained_steering(state, id, queued, answer)
  }
}

type Steering {
  Steering(
    timestamp: Int,
    settled: List(String),
    inputs: List(types.Input),
    shells: List(#(Int, String)),
    entries: List(transcript.Entry),
  )
}

fn commit_drained_steering(
  state: State(message),
  id: String,
  queued: List(Submission),
  answer: Subject(Result(turn.Joined, String)),
) -> actor.Next(State(message), message) {
  let #(ledger, session, provider, cwd) = #(
    runtime.ledger(state.host),
    state.info.id,
    Some(state.info.provider),
    state.info.cwd,
  )
  let letters = turn.letters(queued)
  let drained =
    session_state.State(
      ..state,
      active_submissions: list.append(state.active_submissions, queued),
    )
  drained
  |> session_state.write_then(
    session_shared.with_boundary(drained, fn() {
      // Both queries run inline on the writer. No withdrawal or other
      // delivery can land between this check and delivery, even if it raced
      // the actor's inbox read.
      use settled <- result.try(mail.settled(ledger, session, letters))
      let kept = turn.without_letters(queued, settled)
      use <- bool.guard(kept == [], Ok(Steering(0, settled, [], [], [])))
      let inputs = session_submission.inputs(kept)
      let shells = session_submission.shells(kept, 0)
      use #(timestamp, entries) <- result.map(
        conversation.commit_operations(
          ledger,
          session,
          inputs,
          session_info.Model,
          provider,
          turn.letters(kept),
          session_submission.commits(kept, 0),
          shells,
          session_submission.kinds(kept, 0),
          id,
          cwd,
          [],
        ),
      )
      Steering(timestamp, settled, inputs, shells, entries)
    }),
    fn(state, written) {
      let release = case written {
        Error(_) -> letters
        Ok(#(steering, _)) -> steering.settled
      }
      let state =
        session_state.State(
          ..state,
          active_submissions: turn.without_letters(
            state.active_submissions,
            release,
          ),
        )
      case written {
        Error(error) -> {
          process.send(answer, Error(error))
          state
        }
        Ok(#(Steering(timestamp, settled, inputs, shells, entries), boundary)) -> {
          let kept = turn.without_letters(queued, settled)
          process.send(
            answer,
            Ok(#(timestamp, list.zip(entries, session_submission.riding(kept)))),
          )
          use <- bool.lazy_guard(kept == [], fn() {
            session_state.queue_changed(state)
          })
          session_history.remember_committed(state, inputs, timestamp, boundary)
          |> session_submission.emit(kept, timestamp)
          |> session_submission.membership(id)
          |> session_shell.publish_steered_shells(shells, id, timestamp)
          |> session_namespace.notice_read(kept)
          |> session_state.queue_changed
        }
      }
    },
  )
  |> actor.continue
}

@internal
pub fn handle_report_prefix(
  state: State(message),
  id: String,
  prefix: Option(history_prefix.Prefix),
  reply: Subject(Nil),
) -> actor.Next(State(message), message) {
  process.send(reply, Nil)
  case turn.live(state.activity, id) {
    True -> session_state.State(..state, held_prefix: prefix)
    False -> state
  }
  |> actor.continue
}

@internal
pub fn handle_report_pin(
  state: State(message),
  id: String,
  head: Option(Int),
  reply: Subject(Nil),
) -> actor.Next(State(message), message) {
  process.send(reply, Nil)
  case turn.live(state.activity, id), head, state.pin {
    True, Some(head), provider_request.Pinned(prompt, _) ->
      actor.continue(
        session_state.State(
          ..prepared(state, head),
          pin: provider_request.Pinned(prompt, Some(head)),
        ),
      )
    True, Some(head), provider_request.Unpinned ->
      actor.continue(prepared(state, head))
    True, None, provider_request.Pinned(..) -> {
      let #(ledger, session) = #(runtime.ledger(state.host), state.info.id)
      // Known from here on, even when the note about it was never saved.
      let adopted = session_prompt.loaded_prompt(state)
      session_state.write_then(
        state,
        fn() { conversation.release_prompt_pin(ledger, session, adopted) },
        fn(state, cleared) {
          case cleared {
            Ok(_) ->
              // The head the compacted request reported can land before this.
              session_state.State(..state, pin: provider_request.Unpinned)
            Error(error) ->
              session_state.emit(
                state,
                view.error(
                  "compaction finished but the pinned system prompt could not be released: "
                  <> error,
                ),
              )
          }
        },
      )
      |> actor.continue
    }
    _, _, _ -> actor.continue(state)
  }
}

/// Records the head a prepared request reported. It moves when compaction
/// does, and is saved then, so a pin made after a restart starts at it.
fn prepared(state: State(message), head: Int) -> State(message) {
  let moved = state.prepared_head != Some(head)
  let state = session_state.State(..state, prepared_head: Some(head))
  let #(ledger, session) = #(runtime.ledger(state.host), state.info.id)
  use <- bool.guard(when: !moved, return: state)
  session_state.write_then(
    state,
    fn() { conversation.save_prepared_head(ledger, session, head) },
    fn(state, saved) {
      case saved {
        Ok(_) -> state
        Error(error) ->
          session_state.emit(
            state,
            view.error(
              "the prepared request head could not be saved: " <> error,
            ),
          )
      }
    },
  )
}

@internal
pub fn handle_report_sent(
  state: State(message),
  id: String,
  call: extension.SentCall,
  reply: Subject(Nil),
  signals: Signals(message),
) -> actor.Next(State(message), message) {
  process.send(reply, Nil)
  case turn.live(state.activity, id) {
    True -> {
      let state = session_progress.flush_generating(state, signals)
      session_shared.observe(state, extension.CallSent(call), signals)
      actor.continue(state)
    }
    False -> actor.continue(state)
  }
}

@internal
pub fn handle_report_compacting(
  state: State(message),
  id: String,
  update: compaction.ProgressUpdate,
  reply: Subject(Nil),
) -> actor.Next(State(message), message) {
  process.send(reply, Nil)
  actor.continue(
    session_state.State(
      ..state,
      activity: turn.progress(state.activity, id, update, usage.now()),
    )
    |> session_state.announce,
  )
}

@internal
pub fn handle_request_boundary(
  state: State(message),
  id: String,
  reply: Subject(Result(loop.Refresh, String)),
  on_rest: fn(String, Int) -> message,
) -> actor.Next(State(message), message) {
  use <- bool.lazy_guard(when: !turn.live(state.activity, id), return: fn() {
    session_shared.answer(state, reply, Error("stale run"))
  })
  // A switch that would hand the turn to another profile's agent is not
  // carried here: an agent's conversation cannot take over a turn midway,
  // so the switch stays queued for the turn's end (`session_switch`).
  let applied = case session_switch.waits_for_turn(state) {
    True -> #(state, None)
    False -> session_switch.apply_pending(state)
  }
  let #(state, refreshed) = case applied {
    #(state, Some(selection)) -> #(
      session_state.State(..state, history_rewritten: False),
      Ok(loop.Switched(selection)),
    )
    #(state, None) -> session_shake.reloaded(state)
  }
  session_shared.answer(
    session_kernel_boot.arm_rest(session_shake.release(state), id, on_rest),
    reply,
    refreshed,
  )
}

@internal
pub fn handle_finished(
  state: State(message),
  id: String,
  outcome: Result(Option(String), loop.Failure),
  hooks: TurnHooks(message),
) -> actor.Next(State(message), message) {
  case turn.owner(state.activity, id) {
    Some(run) -> session_turn.finish_run(state, run, outcome, hooks)
    _ -> actor.continue(state)
  }
}

@internal
pub fn session_process_down(
  state: State(message),
  pid: process.Pid,
  hooks: TurnHooks(message),
) -> actor.Next(State(message), message) {
  let state =
    session_state.State(
      ..state,
      watchers: list.filter(state.watchers, fn(watcher) { watcher.owner != pid }),
    )
    |> session_state.watch_glances
  case turn.running(state.activity) {
    Some(run) if run.pid == pid ->
      case run.work {
        turn.Background(reply) ->
          session_turn.background_finish(
            state,
            run,
            reply,
            Error("background call worker stopped"),
            hooks,
          )
        turn.Summary(_, _, reply) ->
          session_turn.summary_finish(
            state,
            run,
            reply,
            Error("the summary worker stopped"),
            hooks,
          )
        _ ->
          session_turn.finish_run(
            state,
            run,
            Error(loop.RunFailed(
              "worker stopped; execution may have had effects",
            )),
            hooks,
          )
      }
    _ -> actor.continue(state)
  }
}

@internal
pub fn handle_admit_compaction(
  state: State(message),
  id: String,
  strategy: Option(String),
  reply: Subject(Result(operations.Receipt, Refusal)),
  signals: Signals(message),
  on_compact: fn(
    State(message),
    Option(String),
    Option(String),
    Subject(Result(turn.CompactionReport, Refusal)),
  ) -> actor.Next(State(message), message),
) -> actor.Next(State(message), message) {
  let request = compaction_action.request(id, state.info.id, strategy)
  let admitted = {
    use previous <- result.try(operations.check(
      runtime.ledger(state.host),
      request,
    ))
    case previous {
      Some(receipt) -> Ok(#(receipt, False))
      None -> {
        use _ <- result.try(
          case state.closing || session_shared.busy(state, signals) {
            True -> Error(refusal.Busy("session must be idle to compact"))
            False -> Ok(Nil)
          },
        )
        store.query(runtime.ledger(state.host), fn(db) {
          operations.admit_compaction_in(
            db,
            request,
            compaction_action.receipt(id, state.info.id, "running", None),
            family.open_in(_, request.target),
          )
        })
      }
    }
  }
  case admitted {
    Error(error) -> session_shared.answer(state, reply, Error(error))
    Ok(#(receipt, False)) -> session_shared.answer(state, reply, Ok(receipt))
    Ok(#(receipt, True)) -> {
      process.send(reply, Ok(receipt))
      on_compact(state, strategy, Some(id), process.new_subject())
    }
  }
}

@internal
pub fn handle_compact(
  state: State(message),
  strategy: Option(String),
  action_id: Option(String),
  reply: Subject(Result(turn.CompactionReport, Refusal)),
  compact_work: message,
  signals: Signals(message),
  boot: BootMessages(message),
  on_persist: fn(String, String) -> message,
) -> actor.Next(State(message), message) {
  use <- bool.lazy_guard(
    when: state.closing || session_shared.busy(state, signals),
    return: fn() {
      let state =
        finish_compaction(
          state,
          action_id,
          reply,
          Error(refusal.Busy("session must be idle to compact")),
          on_persist,
        )
      actor.continue(state)
    },
  )
  // Compaction needs the composition, not a kernel.
  case session_kernel_boot.turn_or_park(state, compact_work, boot) {
    Error(state) -> actor.continue(state)
    Ok(state) -> compact(state, strategy, action_id, reply, signals, on_persist)
  }
}

fn compact(
  state: State(message),
  strategy: Option(String),
  action_id: Option(String),
  reply: Subject(Result(turn.CompactionReport, Refusal)),
  signals: Signals(message),
  on_persist: fn(String, String) -> message,
) -> actor.Next(State(message), message) {
  // The switch keeps its state even when compaction then fails: the runtime
  // already runs the new extension set.
  let #(state, selected) = case session_shared.busy(state, signals) {
    True -> #(state, Error("session must be idle to compact"))
    False -> select_strategy(state, strategy)
  }
  let state = recompose(state)
  let report =
    turn.CompactionReport(
      selection_applied: strategy != None && result.is_ok(selected),
      effective_strategy: option.then(
        session_state.composition(state),
        runtime.compaction_name,
      ),
      state: "failed",
      observation: None,
      failure: None,
    )
  let prepared = {
    use _ <- result.try(selected)
    use _ <- result.try(case turn.running(state.activity) {
      Some(_) -> Error("session must be idle to compact")
      None -> Ok(Nil)
    })
    use #(state, kernel, client) <- result.try(
      session_shared.prepare_submission(state),
    )
    // A session an agent runs compacts through it: the agent holds the
    // history and writes its summaries.
    use driver <- result.try(
      session_provider.configured_agent(state.host, state.home, state.info)
      |> result.map(fn(agent) {
        option.map(agent, session_run.Agent)
        |> option.unwrap(session_run.ModelLoop)
      }),
    )
    use strategy <- result.try(case runtime.compaction_name(kernel) {
      Some(strategy) -> Ok(strategy)
      None -> Error("no compaction strategy is enabled")
    })
    use state <- result.try(session_history.ensure_history(state))
    use history <- result.try(session_shared.projected_entries(state))
    use _ <- result.try(case history {
      [] -> Error("no conversation history to compact")
      _ -> Ok(Nil)
    })
    let run_id = mail.new_id()
    use _ <- result.try(
      store.query(runtime.ledger(state.host), fn(db) {
        store.transaction(db, fn() {
          operations.begin_turn_in(
            db,
            state.info.id,
            run_id,
            usage.now(),
            Some(state.info.cwd),
          )
        })
      }),
    )
    Ok(#(state, kernel, client, driver, strategy, history, run_id))
  }
  case prepared {
    Error(error) -> {
      let state =
        finish_compaction(
          state,
          action_id,
          reply,
          Ok(turn.CompactionReport(..report, failure: Some(error))),
          on_persist,
        )
      actor.continue(state)
    }
    Ok(#(state, kernel, client, driver, strategy, history, run_id)) ->
      actor.continue(session_shared.start_worker(
        state,
        kernel,
        client,
        session_run.Given(history),
        turn.Compaction(
          action_id,
          reply,
          turn.CompactionReport(..report, effective_strategy: Some(strategy)),
        ),
        driver,
        run_id,
        signals,
      ))
  }
}

/// The session's composition, prepared again when a selection change dropped
/// it and no kernel carries one. The change itself already waited on the
/// runtime, so waiting for the composition it built adds little.
fn recompose(state: State(message)) -> State(message) {
  case session_state.composition(state) {
    Some(_) -> state
    None ->
      case runtime.prepare_session(state.host, state.info.id, state.info.cwd) {
        Ok(prepared) -> session_state.State(..state, prepared: Some(prepared))
        _ -> state
      }
  }
}

/// A named strategy becomes the session's own compaction extension, so the
/// projection it saves is the one every later request reads.
fn select_strategy(
  state: State(message),
  strategy: Option(String),
) -> #(State(message), Result(Nil, String)) {
  case strategy {
    None -> #(state, Ok(Nil))
    Some(name) ->
      case runtime.extension_summaries(state.host, state.info.id) {
        Error(error) -> #(state, Error(error))
        Ok(summaries) -> apply_compaction_strategy(state, name, summaries)
      }
  }
}

fn apply_compaction_strategy(
  state: State(message),
  name: String,
  summaries: List(extension.Summary),
) -> #(State(message), Result(Nil, String)) {
  let strategies =
    list.filter(summaries, fn(summary) {
      list.contains(summary.plugins, "compaction")
    })
  case list.find(strategies, fn(summary) { summary.name == name }) {
    Ok(_) -> {
      let #(state, outcome) =
        session_extensions.change(state, selection.SetSession(name, True))
      let state = case outcome {
        Error(_) -> state
        Ok(_) -> {
          let base = "/sessions/" <> state.info.id
          bus.invalidate(
            [base, base <> "/configuration", base <> "/catalog"],
            [state.info.id],
            False,
          )
          state
          |> session_state.invalidate(
            view.StaleSettings,
            base <> "/configuration",
          )
          |> session_state.invalidate(view.StaleCatalog, base <> "/catalog")
        }
      }
      #(state, result.replace(outcome, Nil))
    }
    Error(_) -> #(
      state,
      Error(
        "unknown compaction strategy "
        <> name
        <> "; available: "
        <> string.join(list.map(strategies, fn(summary) { summary.name }), ", "),
      ),
    )
  }
}

@internal
pub fn report_finished_compaction(
  state: State(message),
  run: turn.Run,
  outcome: Result(Nil, String),
  persisted: Result(Int, String),
  on_persist: fn(String, String) -> message,
) -> State(message) {
  case run.work {
    turn.Compaction(action_id, reply, report) -> {
      let failure = case persisted, run.cancelled, outcome {
        Error(error), _, _ -> Some(error)
        _, True, _ -> Some("compaction interrupted")
        _, _, Error(error) -> Some(error)
        _, _, Ok(_) -> None
      }
      finish_compaction(
        state,
        action_id,
        reply,
        Ok(
          turn.CompactionReport(
            ..report,
            state: case failure, report.observation {
              Some(_), _ -> "failed"
              None, Some(_) -> "compacted"
              None, None -> "unchanged"
            },
            failure: failure,
          ),
        ),
        on_persist,
      )
    }
    _ -> state
  }
}

@internal
pub fn finish_compaction(
  state: State(message),
  action_id: Option(String),
  reply: Subject(Result(turn.CompactionReport, Refusal)),
  outcome: Result(turn.CompactionReport, Refusal),
  on_persist: fn(String, String) -> message,
) -> State(message) {
  case action_id {
    None -> {
      process.send(reply, outcome)
      state
    }
    Some(id) -> {
      let #(status, report) = case outcome {
        Ok(report) -> #("completed", Some(report))
        Error(error) -> #(
          "completed",
          Some(turn.CompactionReport(
            selection_applied: False,
            effective_strategy: None,
            state: "failed",
            observation: None,
            failure: Some(refusal.explain(error)),
          )),
        )
      }
      persist_compaction(
        state,
        id,
        compaction_action.receipt(id, state.info.id, status, report),
        on_persist,
      )
    }
  }
}

/// Retry only the terminal write. The running receipt holds the admission
/// slot until this succeeds; owner death uses the existing interruption path.
@internal
pub fn persist_compaction(
  state: State(message),
  id: String,
  response: String,
  on_persist: fn(String, String) -> message,
) -> State(message) {
  case
    store.query(runtime.ledger(state.host), fn(db) {
      operations.finish_compaction_in(db, id, response)
    })
  {
    Ok(_) ->
      session_state.emit(
        state,
        view.Invalidate(
          view.StaleCompaction,
          "/sessions/" <> state.info.id <> "/compactions/" <> id,
        ),
      )
    Error(_) -> {
      let _timer =
        albedo_clock.send_after(state.self, 1000, on_persist(id, response))
      state
    }
  }
}

/// Start the worker that summarizes the rows from `checkpoint` on, which must
/// begin with a user message. Its history is just that tail.
@internal
pub fn start_summary(
  state: State(message),
  checkpoint: Int,
  instructions: Option(String),
  out: Subject(Result(#(String, Int), String)),
  ack: Subject(Result(Nil, Refusal)),
  signals: Signals(message),
) -> actor.Next(State(message), message) {
  let prepared = {
    use #(state, kernel, client) <- result.try(
      session_shared.prepare_submission(state)
      |> result.map_error(refusal.Unavailable),
    )
    // A session an agent runs has its agent write the summary.
    use driver <- result.try(
      session_provider.configured_agent(state.host, state.home, state.info)
      |> result.map(fn(agent) {
        option.map(agent, session_run.Agent)
        |> option.unwrap(session_run.ModelLoop)
      })
      |> result.map_error(refusal.Unavailable),
    )
    use sources <- result.try(
      conversation.load_sources(runtime.ledger(state.host), state.info.id)
      |> refusal.storage,
    )
    let tail = list.filter(sources, fn(row) { row.source.seq >= checkpoint })
    use last <- result.try(case tail {
      [first, ..] if first.source.seq == checkpoint ->
        case transcript.row_class(first.entry.input) {
          "user" ->
            Ok(list.fold(tail, checkpoint, fn(_, row) { row.source.seq }))
          _ -> Error(refusal.CheckpointNotFound)
        }
      _ -> Error(refusal.CheckpointNotFound)
    })
    use inputs <- result.try(
      list.map(tail, fn(row) { row.entry })
      |> session_history.tag_unknown_provider(state.info.provider)
      |> list.reverse
      |> Some
      |> session_history.projected_entries(
        state.info.provider,
        state.info.protocol,
      )
      |> result.map_error(fn(error) {
        refusal.Unavailable("cannot prepare model history: " <> error)
      }),
    )
    Ok(#(state, kernel, client, driver, inputs, last))
  }
  case prepared {
    Error(error) -> session_shared.answer(state, ack, Error(error))
    Ok(#(state, kernel, client, driver, inputs, last)) -> {
      process.send(ack, Ok(Nil))
      actor.continue(
        session_run.start(
          session_shared.stirred(state, signals),
          kernel,
          client,
          session_run.Given(inputs),
          turn.Summary(instructions, last, out),
          driver,
          mail.new_id(),
          signals.run_messages,
        )
        |> session_state.announce,
      )
    }
  }
}
