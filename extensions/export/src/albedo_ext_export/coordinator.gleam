//// The export extension's one coordinator per daemon: it owns the running
//// export, so at most one runs at a time, and every start, cancel and model
//// removal goes through it. The work itself runs on a process it spawns,
//// never on this actor; it only keeps that process's handle, its latest
//// progress, and the admission rules.

import albedo_ext_export/files
import albedo_ext_export/job
import albedo_ext_export/ledger
import albedo_ext_export/model
import albedo_ext_export/stop
import albedo_file
import albedo_file/info
import albedo_local_models as local_models
import albedo_process
import albedo_protect
import albedo_sdk/log
import albedo_sdk/network_context
import albedo_sdk/storage
import albedo_sdk/trace_source
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

/// Why an export could not start.
pub type Refusal {
  /// Another export is running.
  Busy
  /// This build has no program to run the model.
  NoRunner
  /// The job ledger could not be read or written.
  Unrecorded
}

/// Why albedo's copy of the model stayed.
pub type Kept {
  /// An export is running.
  InUse
  /// The files could not be deleted.
  Undeletable
}

pub type Message {
  RemoveModel(reply: Subject(Result(Nil, Kept)))
  Admit(
    id: String,
    bounds: trace_source.Bounds,
    reply: Subject(Result(ledger.Created, Refusal)),
  )
  JobStarted(id: String, cancel: Subject(Nil))
  JobProgress(id: String, progress: job.Progress)
  JobEnded(id: String)
  /// Stops export `id` when it runs, answering once it has stopped.
  CancelJob(id: String, reply: Subject(Nil))
  Live(id: String, reply: Subject(Option(job.Progress)))
  Shutdown(reply: Subject(Nil))
}

type Running {
  Running(
    id: String,
    pid: Pid,
    cancel: Option(Subject(Nil)),
    cancelling: Bool,
    progress: job.Progress,
    waiting: List(Subject(Nil)),
  )
}

type State {
  State(
    self: Subject(Message),
    storage: storage.Storage,
    home: String,
    running: Option(Running),
  )
}

pub fn start(
  storage: storage.Storage,
  home: String,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    actor.initialised(State(self:, storage:, home:, running: None))
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    RemoveModel(reply) -> {
      process.send(reply, remove_model(state))
      actor.continue(state)
    }
    Admit(id, bounds, reply) -> {
      let #(state, answer) = admit(state, id, bounds)
      process.send(reply, answer)
      actor.continue(state)
    }
    JobStarted(id, cancel) ->
      actor.continue({
        use running <- when_running(state, id)
        Some(with_cancel(running, cancel))
      })
    JobProgress(id, progress) ->
      actor.continue({
        use running <- when_running(state, id)
        Some(Running(..running, progress:))
      })
    JobEnded(id) ->
      actor.continue({
        use running <- when_running(state, id)
        // A stopped scan keeps how far it got; a published one recorded its
        // totals itself.
        let _recorded =
          ledger.record_progress(
            state.storage,
            id,
            running.progress.done,
            running.progress.total,
          )
        list.each(running.waiting, process.send(_, Nil))
        None
      })
    CancelJob(id, reply) -> actor.continue(cancel_job(state, id, reply))
    Live(id, reply) -> {
      process.send(reply, progress_of(state, id))
      actor.continue(state)
    }
    Shutdown(reply) -> {
      option.map(state.running, stop_running)
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

/// `running` once its process can be cancelled, which it is at once when a
/// cancel came first.
fn with_cancel(running: Running, cancel: Subject(Nil)) -> Running {
  case running.cancelling {
    True -> process.send(cancel, Nil)
    False -> Nil
  }
  Running(..running, cancel: Some(cancel))
}

fn progress_of(state: State, id: String) -> Option(job.Progress) {
  case state.running {
    Some(running) if running.id == id -> Some(running.progress)
    _ -> None
  }
}

/// `state` with its running export changed by `change`, when that is `id`.
fn when_running(
  state: State,
  id: String,
  change: fn(Running) -> Option(Running),
) -> State {
  case state.running {
    Some(running) if running.id == id -> State(..state, running: change(running))
    _ -> state
  }
}

/// Asks export `id` to stop and answers `reply` once it has, or at once
/// when it does not run.
fn cancel_job(state: State, id: String, reply: Subject(Nil)) -> State {
  case state.running {
    Some(running) if running.id == id -> {
      option.map(running.cancel, process.send(_, Nil))
      let waiting = [reply, ..running.waiting]
      State(
        ..state,
        running: Some(Running(..running, cancelling: True, waiting:)),
      )
    }
    _ -> {
      process.send(reply, Nil)
      state
    }
  }
}

fn remove_model(state: State) -> Result(Nil, Kept) {
  case state.running {
    Some(_) -> Error(InUse)
    None ->
      local_models.remove(model.store(state.home), model.pinned())
      |> result.replace_error(Undeletable)
  }
}

/// Cancels the running export and waits up to five seconds for it to stop
/// its worker; then kills it. Its directory goes at the next startup.
fn stop_running(running: Running) -> Nil {
  let monitor = process.monitor(running.pid)
  case running.cancel {
    Some(cancel) -> process.send(cancel, Nil)
    None -> Nil
  }
  let stopped =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  case stopped {
    Ok(Nil) -> Nil
    Error(Nil) -> albedo_process.unlink_and_kill(running.pid)
  }
}

/// An identified create of a known job answers that job even while another
/// runs, so a client may safely ask again.
fn admit(
  state: State,
  id: String,
  bounds: trace_source.Bounds,
) -> #(State, Result(ledger.Created, Refusal)) {
  let refusal = case ledger.get(state.storage, id), state.running {
    Error(_), _ -> Some(Unrecorded)
    Ok(Some(_)), _ -> None
    Ok(None), Some(_) -> Some(Busy)
    Ok(None), None ->
      case model.runner() {
        Ok(_) -> None
        Error(Nil) -> Some(NoRunner)
      }
  }
  case refusal {
    Some(refusal) -> #(state, Error(refusal))
    None -> create(state, id, bounds)
  }
}

fn create(
  state: State,
  id: String,
  bounds: trace_source.Bounds,
) -> #(State, Result(ledger.Created, Refusal)) {
  let created =
    ledger.create(state.storage, id, bounds) |> result.replace_error(Unrecorded)
  case created {
    Ok(ledger.Inserted(job)) -> {
      sweep(state)
      #(State(..state, running: Some(launch(state, job))), created)
    }
    _ -> #(state, created)
  }
}

/// Removes the directories of exports that no longer exist, such as those
/// of a deleted session, whose rows went with it.
fn sweep(state: State) -> Nil {
  case ledger.owners(state.storage) {
    Ok(owners) -> prune(state.home, list.map(owners, fn(owner) { owner.0 }))
    Error(_) -> Nil
  }
}

/// Deletes every export directory under `home` whose job is not in `kept`.
pub fn prune(home: String, kept: List(String)) -> Nil {
  let root = files.jobs_root(home)
  use name <- list.each(info.list(root) |> result.unwrap([]))
  case list.contains(kept, name) {
    True -> Nil
    False -> {
      let _deleted = albedo_file.delete_tree(albedo_file.join(root, name))
      Nil
    }
  }
}

fn launch(state: State, record: ledger.Job) -> Running {
  let State(self:, storage:, home:, ..) = state
  let pid =
    network_context.spawn_unlinked(fn() {
      let cancel = process.new_subject()
      process.send(self, JobStarted(record.id, cancel))
      let run = fn() {
        job.run(
          job.Context(
            storage:,
            job: record,
            models: model.store(home),
            home:,
            cancel:,
            report: fn(progress) {
              process.send(self, JobProgress(record.id, progress))
            },
          ),
        )
      }
      let outcome = case albedo_protect.rescue(run) {
        Ok(outcome) -> outcome
        Error(crash) -> {
          // The exception reason can contain unredacted history.
          log.error(
            "Export job "
            <> record.id
            <> " crashed: "
            <> atom.to_string(crash.class),
          )
          job.Stopped(stop.Failed(ledger.Internal))
        }
      }
      case outcome {
        job.Published -> Nil
        job.Stopped(stopped) -> discard(storage, home, record.id, stopped)
      }
      process.send(self, JobEnded(record.id))
    })
  Running(
    id: record.id,
    pid:,
    cancel: None,
    cancelling: False,
    progress: job.Progress(job.Checking, 0, 0),
    waiting: [],
  )
}

/// Records why the export stopped and removes what it wrote.
fn discard(
  storage: storage.Storage,
  home: String,
  id: String,
  stopped: stop.Stop,
) -> Nil {
  let _failed = case stopped {
    stop.Failed(failure) -> ledger.fail(storage, id, failure)
    stop.Cancelled -> Ok(Nil)
  }
  let _deleted = albedo_file.delete_tree(files.directory(home, id))
  let _dropped = ledger.drop_findings(storage, id)
  Nil
}
