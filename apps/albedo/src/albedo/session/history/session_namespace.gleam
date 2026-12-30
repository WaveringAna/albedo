//// Persistence and user-visible lifecycle notices for a session's Python namespace.

import albedo/kernel as python
import albedo/kernel/execution/state_file
import albedo/kernel/journal
import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/cell_title
import albedo/observation/events as view
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/submission as submitted
import albedo/runtime
import albedo/runtime/state as runtime_state
import albedo/session/history/notice
import albedo/session/history/session_history
import albedo/session/session_state
import albedo/workspace/ssh
import albedo_bytes/scalars
import albedo_env/log
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/letter
import albedo_sdk/location
import albedo_sdk/storage
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import gleam/string

const lost_sentence = "The python kernel got reset and all variables are lost"

pub const lost_notice = "<system-notice>" <> lost_sentence <> "</system-notice>"

const restarted_sentence =
  "restarted the python kernel with /kernel restart, so all variables are lost."

pub type KernelObservation {
  KernelObservation(
    instance_id: Option(String),
    build: Option(String),
    state: runtime_state.KernelState,
    stage: Option(String),
    stale: Option(python.Stale),
    live_job_count: Option(Int),
    running_jobs: Option(List(sdk_kernel.Job)),
  )
}

/// The stream's view of those facts: what a watching client draws.
pub fn kernel_facts(observed: KernelObservation) -> view.KernelFacts {
  view.KernelFacts(
    instance_id: observed.instance_id,
    build: observed.build,
    state: observed.state,
    stage: observed.stage,
    stale: observed.stale,
    live_job_count: observed.live_job_count,
    running_jobs: observed.running_jobs,
  )
}

/// The kernel's port owner sends `state.kernel_changed` when its job facts
/// change, so a watching client learns of a job starting or ending without a
/// status read. A stale notification from a kernel this session dropped
/// re-observes whatever it holds now and publishes nothing when that is
/// unchanged.
fn watch_kernel(
  state: session_state.State(message),
) -> session_state.State(message) {
  case state.kernel {
    None -> state
    Some(kernel) -> {
      let owner = state.self
      let changed = state.kernel_changed
      python.watch(kernel.kernel, fn() { process.send(owner, changed) })
      state
    }
  }
}

/// A kernel the session will not observe again stops publishing to it.
pub fn forget(kernel: runtime.Session) -> Nil {
  python.unwatch(kernel.kernel)
}

/// Publish the kernel's facts now, if they differ from what the stream carried.
pub fn announce_kernel(
  state: session_state.State(message),
) -> session_state.State(message) {
  case state.kernel {
    // Only a held kernel can notify this session. Late notifications after a
    // release must not query the runtime from inside the actor.
    None -> state
    Some(kernel) ->
      case held_observation(state, kernel) {
        Error(_) -> state
        Ok(observed) -> {
          let facts = kernel_facts(observed)
          let was_busy =
            option.map(state.announced_kernel, fn(previous) { previous.state })
            == Some(runtime_state.KernelBusy)
          let state = session_state.announce_kernel(state, facts)
          case facts.state == runtime_state.KernelBusy && !was_busy {
            True -> session_state.emit(state, view.note("daemon", busy_text))
            False -> state
          }
        }
      }
  }
}

/// The kernel's facts as a read the caller finishes. A held kernel is observed
/// now; without one only the runtime knows what is loaded, and the runtime
/// stops kernels inline, so it can take seconds to answer: the caller waits
/// for it, never the session's actor.
pub fn kernel_observer(
  state: session_state.State(message),
) -> fn() -> Result(KernelObservation, String) {
  case state.kernel {
    None -> {
      // A remote session waits on its host before it boots, and the host's
      // first visit copies the kernel over then: that wait shows its stage too.
      let #(host, id, cwd, booting, waiting) = #(
        state.host,
        state.info.id,
        state.info.cwd,
        state.booting != None,
        state.workspace_probe != None,
      )
      fn() {
        use loaded <- result.try(runtime.observe_loaded(
          host,
          id,
          waiting: runtime_state.observe_call_ms,
        ))
        Ok(loaded_observation(loaded, cwd, booting, waiting))
      }
    }
    Some(kernel) -> {
      let observed = held_observation(state, kernel)
      fn() { observed }
    }
  }
}

fn loaded_observation(
  loaded: runtime_state.LoadedObservation,
  cwd: String,
  booting: Bool,
  waiting: Bool,
) -> KernelObservation {
  let phase = case booting {
    True -> runtime_state.KernelBooting
    False -> loaded.phase
  }
  KernelObservation(
    option.map(loaded.kernel, fn(observed) { observed.instance_id })
      |> option.or(loaded.recorded_kernel_id),
    option.then(loaded.kernel, fn(observed) { observed.build }),
    phase,
    preparation_stage(cwd, waiting || phase == runtime_state.KernelBooting),
    option.then(loaded.kernel, fn(observed) { observed.stale }),
    case loaded.kernel, phase {
      Some(observed), _ -> Some(observed.live_job_count)
      None, runtime_state.NoKernel -> Some(0)
      _, _ -> None
    },
    case loaded.kernel, phase {
      Some(observed), _ -> Some(observed.running_jobs)
      None, runtime_state.NoKernel -> Some([])
      _, _ -> None
    },
  )
}

fn held_observation(
  state: session_state.State(message),
  kernel: runtime.Session,
) -> Result(KernelObservation, String) {
  let stage = preparation_stage(state.info.cwd, state.booting != None)
  case runtime.kernel_observation(kernel) {
    Ok(observed) ->
      Ok(KernelObservation(
        Some(observed.instance_id),
        observed.build,
        case state.booting, observed.linked, observed.busy {
          Some(_), _, _ -> runtime_state.KernelBooting
          None, True, _ -> runtime_state.KernelAttached
          None, False, True -> runtime_state.KernelBusy
          None, False, False -> runtime_state.KernelReattaching
        },
        stage,
        observed.stale,
        Some(observed.live_job_count),
        Some(observed.running_jobs),
      ))
    Error(_) ->
      case runtime.alive(kernel) {
        True -> Error("kernel observation unavailable")
        False ->
          Ok(KernelObservation(
            None,
            None,
            runtime_state.KernelLost,
            stage,
            None,
            None,
            None,
          ))
      }
  }
}

const busy_text =
  "the python kernel is busy and has not answered since the daemon restarted; /kernel restart replaces it"

fn preparation_stage(workspace: String, preparing: Bool) -> Option(String) {
  case preparing, location.parse(workspace) {
    True, Ok(location.Remote(..) as at) ->
      location.ssh_target(at)
      |> result.map(ssh.step)
      |> result.unwrap("")
      |> fn(step) {
        case step {
          "" -> None
          _ -> Some(step)
        }
      }
    _, _ -> None
  }
}

fn because(reason: Option(String)) -> String {
  case reason {
    Some(why) ->
      " (" <> string.replace(why, "<", "") |> string.replace(">", "") <> ")"
    None -> ""
  }
}

fn lost_text(
  jobs: List(String),
  cells: List(#(String, String)),
  reason: Option(String),
) -> String {
  "python kernel restarted"
  <> because(reason)
  <> "; earlier variables are gone, the transcript is intact"
  <> ended_counts(jobs, cells)
}

/// An idle release can use the full budget; shutdown must not wait on a large namespace.
const state_timeout = 30_000

pub const close_state_timeout = 5000

pub fn save_state(
  home: String,
  id: String,
  kernel: runtime.Session,
) -> Result(python.Saved, String) {
  save_state_within(home, id, kernel, state_timeout)
}

pub fn save_state_within(
  home: String,
  id: String,
  kernel: runtime.Session,
  timeout_ms: Int,
) -> Result(python.Saved, String) {
  case state_file.path(home, id) {
    None -> Error("session has no state file")
    Some(path) ->
      runtime.save_state(kernel, path, timeout_ms)
      |> result.replace_error("the kernel could not write its variables")
  }
}

/// Whether the kernel may stop after this save. A failed save keeps it, and so
/// does one that lost retained output, unless a person asked for the release.
/// Names the save skipped keep it only while a turn still runs: at rest they
/// are named again when the namespace comes back.
pub fn may_release(
  saved: Result(python.Saved, String),
  automatic automatic: Bool,
  resting resting: Bool,
) -> Bool {
  case saved, automatic {
    Error(_), _ -> False
    Ok(python.Saved(output_lost: Some([_, ..]), ..)), True -> False
    Ok(python.Saved(missed: [_, ..], ..)), True -> resting
    Ok(_), _ -> True
  }
}

/// Records a release in the daemon log, naming the session and the kernel's
/// pid, so a reader can tell a release from a kernel that died.
pub fn log_release(
  id: String,
  kernel: runtime.Session,
  automatic: Bool,
) -> Nil {
  let pid = case runtime.kernel_pid(kernel) {
    Ok(pid) -> int.to_string(pid)
    Error(Nil) -> "unknown"
  }
  log.warning(
    "kernel released: session "
    <> id
    <> " pid "
    <> pid
    <> case automatic {
      True -> " (automatic)"
      False -> " (requested)"
    },
  )
}

fn names(values: List(String)) -> String {
  string.join(list.take(values, 40), ", ")
}

/// The first names, and how many more there are, for a line a person reads.
fn few_names(values: List(String)) -> String {
  let #(shown, rest) = list.split(values, 5)
  string.join(shown, ", ")
  <> case list.length(rest) {
    0 -> ""
    more -> " and " <> int.to_string(more) <> " more"
  }
}

fn human_size(bytes: Int) -> String {
  case bytes {
    bytes if bytes >= 1024 * 1024 -> int.to_string(bytes / 1_048_576) <> " MB"
    bytes -> int.to_string(bytes / 1024) <> " KB"
  }
}

fn largest(saved: python.Saved) -> String {
  saved.largest
  |> list.map(fn(entry) { entry.0 <> " (" <> human_size(entry.1) <> ")" })
  |> names
}

fn missed_names(missed: List(#(String, String))) -> String {
  list.map(missed, fn(entry) { entry.0 <> " (" <> entry.1 <> ")" })
  |> string.join(", ")
}

/// What the model is told when a saved namespace came back, or nothing. A
/// restore is lossless when no variable was missed, no job or cell ended, every
/// definition re-ran, and the kernel reports no retained output or job book
/// lost; it says nothing then. Old states without output accounting do not
/// imply a loss. Library-internal module state is not detectable.
fn restored_notice(
  saved: python.Saved,
  jobs: List(String),
  cells: List(#(String, String)),
  reason: Option(String),
) -> Option(String) {
  use <- bool.guard(
    when: lossless(saved, jobs, cells) && reason == None,
    return: None,
  )
  let notice = detailed_restored_notice(saved, jobs, cells, reason)
  log.warning(notice)
  Some(notice)
}

/// Whether a restore brought everything back: every variable read, nothing
/// the old kernel ran ended, and its retained output known to have survived.
fn lossless(
  saved: python.Saved,
  jobs: List(String),
  cells: List(#(String, String)),
) -> Bool {
  case saved.missed, jobs, cells, saved.output_lost {
    [], [], [], Some([]) | [], [], [], None -> True
    _, _, _, _ -> False
  }
}

fn detailed_restored_notice(
  saved: python.Saved,
  jobs: List(String),
  cells: List(#(String, String)),
  reason: Option(String),
) -> String {
  notice.wrap(
    "The python kernel restarted"
    <> because(reason)
    <> ". These variables were restored from disk: "
    <> names(saved.names)
    <> case saved.defs {
      [] -> ""
      defs ->
        ". Functions, classes, and imports re-run from source: " <> names(defs)
    }
    <> case saved.missed {
      [] -> ""
      missed -> ". These were not restored: " <> missed_names(missed)
    }
    <> case saved.largest {
      [] -> ""
      _ -> ". Largest saved variables: " <> largest(saved)
    }
    <> case saved.output_lost {
      Some([_, ..] as lost) ->
        ". Retained output or plugin state not restored: "
        <> string.join(lost, ", ")
      _ -> ""
    }
    <> "."
    <> ended_clauses(jobs, cells, "the restart"),
  )
}

/// What a replaced kernel took with it, as a notice says it: the jobs that
/// were stopped and the cells that ended, `by` naming the cause.
fn ended_clauses(
  jobs: List(String),
  cells: List(#(String, String)),
  by: String,
) -> String {
  let stopped = case jobs {
    [] -> ""
    _ -> " Jobs stopped by " <> by <> ": " <> string.join(jobs, ", ") <> "."
  }
  let ended = case cells {
    [] -> ""
    _ -> " Cells ended by " <> by <> ": " <> listed(cells) <> "."
  }
  stopped <> ended
}

fn counted(count: Int, noun: String) -> String {
  int.to_string(count)
  <> " "
  <> noun
  <> case count {
    1 -> ""
    _ -> "s"
  }
}

/// The same, counted, for the stream note.
fn ended_counts(jobs: List(a), cells: List(b)) -> String {
  case jobs, cells {
    [], [] -> ""
    _, _ ->
      "; stopped "
      <> counted(list.length(jobs), "job")
      <> ", ended "
      <> counted(list.length(cells), "cell")
  }
}

/// The notice for a kernel booted because the previous one could not be
/// reached: the previous one still runs until the daemon ends it, so its
/// jobs are named as left behind, not stopped.
fn unreachable_notice(
  revived: Result(python.Saved, python.Error),
  jobs: List(String),
  cells: List(#(String, String)),
) -> String {
  notice.wrap(
    "The previous python kernel could not be reached, so this is a new one; its variables and jobs are not available in it."
    <> case revived {
      Ok(saved) if saved.names != [] ->
        " These variables were restored from an earlier save on disk: "
        <> names(saved.names)
        <> "."
      _ -> ""
    }
    <> case jobs {
      [] -> ""
      _ ->
        " Jobs left in the unreachable kernel: "
        <> string.join(jobs, ", ")
        <> "."
    }
    <> ended_clauses([], cells, "the restart"),
  )
}

const unreachable_text =
  "python kernel could not be reached; a new one started without its variables and jobs"

/// The reset notice; it names why the kernel died and the jobs and cells the
/// reset ended, if any.
fn lost_notice_for(
  jobs: List(String),
  cells: List(#(String, String)),
  reason: Option(String),
) -> String {
  case jobs, cells, reason {
    [], [], None -> lost_notice
    _, _, _ ->
      notice.wrap(
        lost_sentence
        <> because(reason)
        <> "."
        <> ended_clauses(jobs, cells, "the restart"),
      )
  }
}

/// The session after `/kernel restart`, by the user or by the agent `by`
/// names: its started cells are
/// journaled as ended, and the model's next input says the variables are gone
/// and names the jobs and cells the restart ended. Returns the ended cells'
/// ids.
pub fn restarted(
  state: session_state.State(message),
  jobs: List(sdk_kernel.Job),
  by: Option(String),
) -> #(session_state.State(message), List(String)) {
  let #(state, ended) = end_unfinished(state)
  let jobs = list.map(jobs, fn(job) { #(job.id, short(job.command)) }) |> labels
  let restarter = case by {
    None -> "The user"
    Some(name) -> name <> ", which started you,"
  }
  let notice =
    notice.wrap(
      restarter
      <> " "
      <> restarted_sentence
      <> ended_clauses(jobs, ended, "the restart"),
    )
  let state =
    set_notice(state, Some(session_state.KernelNotice(notice, True)))
    |> noted(Some(lost_text(jobs, ended, None)))
  #(state, list.map(ended, fn(cell) { cell.0 }))
}

/// The stream note for a restore, only when it lost something: a kernel
/// coming back whole between turns is routine, and a note each time is noise.
@internal
pub fn restored_text(
  saved: python.Saved,
  jobs: List(String),
  cells: List(#(String, String)),
  reason: Option(String),
) -> Option(String) {
  use <- bool.guard(lossless(saved, jobs, cells) && reason == None, None)
  Some(
    "python kernel restarted"
    <> because(reason)
    <> "; restored "
    <> counted(list.length(saved.names), "variable")
    <> " from disk"
    <> case saved.missed {
      [] -> ""
      missed ->
        "; "
        <> int.to_string(list.length(missed))
        <> " not restored: "
        <> list.map(missed, pair.first) |> few_names
    }
    <> ended_counts(jobs, cells),
  )
}

/// The stream note for a release, only when the save left something out:
/// one that saved every variable is routine, like the restore after it.
pub fn released_text(
  saved: Result(python.Saved, String),
  reason: String,
) -> Option(String) {
  let prefix = "python kernel released: " <> reason <> "; "
  case saved {
    Ok(python.Saved(missed: [], ..)) -> None
    Ok(python.Saved(names, missed, engine, ..)) ->
      Some(
        prefix
        <> int.to_string(list.length(names))
        <> " variables saved to disk, "
        <> int.to_string(list.length(missed))
        <> case engine {
          "pickle" ->
            " skipped (source definitions are restored when available)"
          _ -> " skipped"
        },
      )
    Error(_) -> Some(prefix <> "variables are gone, the transcript is intact")
  }
}

/// The session's kernel when it has a live, current one. A dead one is
/// dropped, so the caller asks the runtime for a replacement; so is a stale
/// one nothing keeps, and the runtime swaps it before handing it back.
pub fn ready(
  state: session_state.State(message),
) -> #(session_state.State(message), Option(runtime.Session)) {
  case state.kernel {
    Some(kernel) ->
      case runtime.alive(kernel) && !runtime_state.upgradable(kernel) {
        True -> #(state, Some(kernel))
        False -> {
          forget(kernel)
          #(session_state.State(..state, kernel: None), None)
        }
      }
    None -> #(state, None)
  }
}

/// The kernel now owned, its notice recorded for the next message and the
/// restart reported to the stream.
fn adopted(
  state: session_state.State(message),
  kernel: runtime.Session,
  notice: Option(session_state.KernelNotice),
  text: Option(String),
) -> session_state.State(message) {
  session_state.State(..state, kernel: Some(kernel))
  |> set_notice(notice)
  |> noted(text)
}

/// The kernel's notice for the model waits in the session's inbox as a note
/// from `kernel`: it rides with the next turn, or joins a running one at its
/// next step. A newer notice replaces one no turn has read yet.
pub fn set_notice(
  state: session_state.State(message),
  notice: Option(session_state.KernelNotice),
) -> session_state.State(message) {
  let db = runtime.ledger(state.host)
  let _posted = case notice {
    Some(session_state.KernelNotice(text, _)) ->
      mail.post_input(
        db,
        input.Input(
          state.info.id,
          input.Daemon(notice_origin),
          letter.Note,
          text,
          text,
          letter.NextTurn,
          input.Latest(notice_key),
        ),
      )
      |> result.replace(Nil)
      |> result.map_error(input.refused_text)
    None ->
      mail.withdraw(db, state.info.id, notice_key)
      |> result.replace(Nil)
  }
  session_state.State(..state, notice: notice)
}

/// The origin of the kernel's notices, which the transcript records as
/// notices rather than notes.
pub const notice_origin = "kernel"

const notice_key = "kernel-notice"

/// A turn read the kernel's notice: it is among `submissions`.
pub fn notice_read(
  state: session_state.State(message),
  submissions: List(submitted.Submission),
) -> session_state.State(message) {
  use <- bool.guard(
    when: !list.any(submissions, fn(submission) {
      submission.source == submitted.Note(notice_origin)
    }),
    return: state,
  )
  session_state.State(..state, notice: None)
}

/// `state` with the kernel note shown on the stream, when there is one.
pub fn noted(
  state: session_state.State(message),
  text: Option(String),
) -> session_state.State(message) {
  case text {
    Some(text) -> session_state.emit(state, view.note("daemon", text))
    None -> state
  }
}

/// Take a kernel the runtime just opened. A session with history had a
/// namespace the model still believes in, so its saved variables are revived
/// and the gap named. Every origin but `Kept` records a model-facing notice
/// alongside the stream note, so the model learns what carried over, what was
/// lost, and what is still running.
pub fn adopt(
  state: session_state.State(message),
  kernel: runtime.Session,
  held: conversation.Held,
) -> session_state.State(message) {
  // Watching and publishing are one step: a client that kept the old kernel's
  // job count must not wait for the next job to start to see it end.
  session_state.State(..state, released: None)
  |> adopted_origin(kernel, held)
  |> watch_kernel
  |> announce_kernel
}

fn adopted_origin(
  state: session_state.State(message),
  kernel: runtime.Session,
  held: conversation.Held,
) -> session_state.State(message) {
  case runtime.origin(kernel) {
    runtime_state.Resumed -> resumed(state, kernel, held)
    runtime_state.Upgraded(carried) -> upgraded(state, kernel, carried)
    runtime_state.Kept -> session_state.State(..state, kernel: Some(kernel))
    runtime_state.Fresh(lost_jobs, loss_reason, unreachable, fallback) ->
      revive(state, kernel, lost_jobs, loss_reason, unreachable, held)
      |> fallen_back(fallback)
  }
}

/// A kernel that started from the last python tree that booted, because the
/// daemon's own failed at startup: the model is told why, whatever else its
/// first turn hears, so a broken edit is fixed instead of guessed at.
fn fallen_back(
  state: session_state.State(message),
  fallback: Option(String),
) -> session_state.State(message) {
  case fallback {
    None -> state
    Some(reason) -> {
      let notice =
        notice.wrap(
          "This python kernel runs the last albedo python code that started cleanly, because the current priv/python failed at startup: "
          <> reason
          <> ". Fix that code; the session's next new kernel uses it once it starts.",
        )
      set_notice(
        state,
        Some(session_state.KernelNotice(
          option.unwrap(state.notice, session_state.KernelNotice("", False)).text
            <> notice,
          False,
        )),
      )
      |> session_state.emit(view.note("daemon", fallback_text))
    }
  }
}

const fallback_text =
  "python kernel started from the last code that booted; the current python code fails at startup"

/// What is still running in a kernel the session just adopted: live jobs and
/// started cells without a recorded end, each as `(id, display)`.
type Running {
  Running(jobs: List(#(String, String)), cells: List(#(String, String)))
}

fn short(text: String) -> String {
  scalars.take(string.trim(text), 100)
}

/// Built from what the port owner observes and the cells journal, never from
/// a new kernel frame: a reattached kernel may run an older bundle that must
/// not be asked for anything it does not understand.
fn still_running(
  state: session_state.State(message),
  kernel: runtime.Session,
) -> Running {
  let jobs =
    runtime.kernel_observation(kernel)
    |> result.map(fn(observed) {
      python.awaited_jobs(observed)
      |> list.map(fn(job) { #(job.id, short(job.command)) })
    })
    |> result.unwrap([])
  let cells =
    journal.unfinished(storage.host(runtime.ledger(state.host)), state.info.id)
    |> result.map(fn(cells) {
      list.map(cells, fn(cell) {
        #(cell.0, short(cell_title.first_line(cell.1)))
      })
    })
    |> result.unwrap([])
  Running(jobs, cells)
}

fn labels(items: List(#(String, String))) -> List(String) {
  list.map(items, fn(item) { item.0 <> " (" <> item.1 <> ")" })
}

fn listed(items: List(#(String, String))) -> String {
  string.join(labels(items), ", ")
}

fn clause(prefix: String, items: List(#(String, String))) -> String {
  case items {
    [] -> ""
    _ -> prefix <> listed(items)
  }
}

fn resumed_notice(running: Running) -> String {
  notice.wrap(
    "The python kernel reattached; its variables and jobs carried on"
    <> clause(". Jobs still running: ", running.jobs)
    <> clause(". Background cells still running: ", running.cells)
    <> case running {
      Running([], []) -> ". Nothing was running."
      _ -> ". Anything without a result yet is still running, not lost."
    },
  )
}

fn resumed_text(running: Running) -> String {
  "python kernel reattached; its variables and jobs carried on"
  <> case running.jobs, running.cells {
    [], [] -> ""
    jobs, cells ->
      "; "
      <> int.to_string(list.length(jobs))
      <> " jobs and "
      <> int.to_string(list.length(cells))
      <> " cells still running"
  }
}

fn resumed(
  state: session_state.State(message),
  kernel: runtime.Session,
  held: conversation.Held,
) -> session_state.State(message) {
  let running = still_running(state, kernel)
  // A session with history is told the kernel carried on even when nothing
  // runs, so it need not probe its variables; what still runs must not be
  // mistaken for what the restart killed.
  let state = session_state.State(..state, kernel: Some(kernel))
  case running, held.rows {
    Running([], []), False -> state
    _, _ ->
      set_notice(
        state,
        Some(session_state.KernelNotice(resumed_notice(running), False)),
      )
  }
  |> session_state.emit(view.note("daemon", resumed_text(running)))
}

/// What an ended cell's journal records: the swap stopped its kernel, so it
/// can never deliver its own result.
const interrupted_text =
  "[cell ended when its kernel was replaced; effects unknown]"

/// Journal the session's started cells that never recorded an end as
/// interrupted: the old kernel is stopped, so they ended with it. The pair
/// each becomes names it in the upgrade notice.
fn end_unfinished(
  state: session_state.State(message),
) -> #(session_state.State(message), List(#(String, String))) {
  let ledger = storage.host(runtime.ledger(state.host))
  let unfinished =
    journal.unfinished(ledger, state.info.id) |> result.unwrap([])
  let #(state, ended) =
    list.fold(unfinished, #(state, []), fn(acc, cell) {
      let #(state, ended) = acc
      let #(id, source) = cell
      let outcome =
        python.Outcome(
          id,
          cell_status.Interrupted,
          interrupted_text,
          "",
          False,
          [],
          [],
          None,
        )
      let state = case journal.finish(ledger, id, Ok(outcome)) {
        Ok(_) -> state
        Error(reason) ->
          session_state.emit(
            state,
            view.error(
              "cell " <> id <> " could not be recorded interrupted: " <> reason,
            ),
          )
      }
      #(state, [#(id, cell_title.first_line(source)), ..ended])
    })
  #(state, list.reverse(ended))
}

fn upgraded(
  state: session_state.State(message),
  kernel: runtime.Session,
  carried: python.Carried,
) -> session_state.State(message) {
  let #(state, ended) = end_unfinished(state)
  adopted(
    state,
    kernel,
    Some(session_state.KernelNotice(upgraded_notice(carried, ended), False)),
    Some(upgraded_text(carried, ended)),
  )
}

/// What the swap replaced the kernel for, as the notice and note say it.
fn upgraded_to(reason: python.Stale) -> String {
  case reason {
    python.Bundle -> "the new python bundle"
    python.Modules -> "the session's new extension modules"
    python.Protocol -> "the current kernel protocol"
  }
}

fn upgraded_notice(
  carried: python.Carried,
  ended: List(#(String, String)),
) -> String {
  let saved = carried.saved
  notice.wrap(
    "The python kernel was upgraded to "
    <> upgraded_to(carried.reason)
    <> ". "
    <> case saved.names {
      [] -> "No variables were restored"
      _ -> "Restored: " <> names(saved.names)
    }
    <> case saved.defs {
      [] -> ""
      defs ->
        ". Functions, classes, and imports re-run from source: " <> names(defs)
    }
    <> case saved.missed {
      [] -> "."
      missed -> ". Not carried: " <> missed_names(missed) <> "."
    }
    <> ended_clauses(carried.stopped_jobs, ended, "the swap")
    <> " Retained output from before the upgrade is gone; the cells journal keeps every cell's source and recorded result. Imports and definitions from earlier cells are gone unless named here.",
  )
}

fn upgraded_text(
  carried: python.Carried,
  ended: List(#(String, String)),
) -> String {
  "python kernel upgraded to "
  <> upgraded_to(carried.reason)
  <> "; restored "
  <> int.to_string(list.length(carried.saved.names))
  <> " variables"
  <> case carried.saved.missed {
    [] -> ""
    missed -> ", " <> int.to_string(list.length(missed)) <> " not carried"
  }
  <> ended_counts(carried.stopped_jobs, ended)
}

/// Adopt only the actual settled runtime handle carried by the completion.
pub fn upgrade(
  state: session_state.State(message),
  report: runtime.KernelUpgrade,
) -> session_state.State(message) {
  case report.session {
    Some(kernel) -> adopt(state, kernel, session_history.held(state.history))
    None -> {
      let _forgotten = option.map(state.kernel, forget)
      session_state.State(..state, kernel: None) |> announce_kernel
    }
  }
}

/// A kernel that booted where the session had one: its variables come back
/// from disk when they were saved, and what the old kernel was running is
/// named as ended, since it is not running anywhere. A namespace that was
/// reset or restarted on purpose stays empty, keeping the notice that says so.
fn revive(
  state: session_state.State(message),
  kernel: runtime.Session,
  lost_jobs: List(#(String, String)),
  loss_reason: Option(String),
  unreachable: Bool,
  held: conversation.Held,
) -> session_state.State(message) {
  let cleared = case state.notice {
    Some(session_state.KernelNotice(_, True)) -> True
    Some(_) -> False
    None -> False
  }
  // A lazy kernel's first boot comes after its turn is committed: a
  // transcript without a tool result never had a namespace to lose.
  case cleared || !held.tool_results {
    True -> session_state.State(..state, kernel: Some(kernel))
    False -> revive_saved(state, kernel, lost_jobs, loss_reason, unreachable)
  }
}

fn revive_saved(
  state: session_state.State(message),
  kernel: runtime.Session,
  lost_jobs: List(#(String, String)),
  loss_reason: Option(String),
  unreachable: Bool,
) -> session_state.State(message) {
  let #(state, ended) = end_unfinished(state)
  let jobs = list.map(lost_jobs, fn(job) { #(job.0, short(job.1)) }) |> labels
  let revived = case state_file.path(state.home, state.info.id) {
    Some(path) -> runtime.load_state(kernel, path, state_timeout)
    None -> Error(python.Invalid("session has no state file"))
  }
  // A namespace saved with no variables came back whole too: only a state
  // that could not be read means the variables are lost.
  case revived {
    _ if unreachable ->
      adopted(
        state,
        kernel,
        Some(session_state.KernelNotice(
          unreachable_notice(revived, jobs, ended),
          False,
        )),
        Some(unreachable_text),
      )
    Ok(saved) ->
      adopted(
        state,
        kernel,
        option.map(restored_notice(saved, jobs, ended, loss_reason), fn(text) {
          session_state.KernelNotice(text, False)
        }),
        restored_text(saved, jobs, ended, loss_reason),
      )
    _ ->
      adopted(
        state,
        kernel,
        Some(session_state.KernelNotice(
          lost_notice_for(jobs, ended, loss_reason),
          True,
        )),
        Some(lost_text(jobs, ended, loss_reason)),
      )
  }
}
