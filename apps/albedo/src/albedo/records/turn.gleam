//// A session's run bookkeeping as plain values: what a submission may do,
//// whether a late worker message still belongs to the active run, and which
//// stage a finished run leaves behind. The session actor performs every
//// effect but the cancel latch and its wake; these functions only decide, so
//// the rules are testable without a kernel, a provider, or an actor.

import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/submission.{
  type Queued, type Submission, Queued, Submission,
} as submitted
import albedo_process/atomic.{type Atomic}
import albedo_sdk/compaction
import albedo_sdk/letter as mail_value
import albedo_sdk/session_info
import albedo_sdk/transcript
import albedo_wire/sessions as wire
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set

pub type CompactionObservation {
  CompactionObservation(
    observed: Option(compaction.Observation),
    evicted: Int,
    summary: String,
  )
}

pub type CompactionReport {
  CompactionReport(
    selection_applied: Bool,
    effective_strategy: Option(String),
    state: wire.CompactionResultState,
    observation: Option(CompactionObservation),
    failure: Option(String),
  )
}

pub type Work {
  Compaction(
    action_id: Option(String),
    reply: process.Subject(Result(CompactionReport, Refusal)),
    report: CompactionReport,
  )
  /// An extension's background call: commits nothing and publishes
  /// nothing; its outcome goes back to `reply`.
  Background(reply: process.Subject(Result(compaction.Answer, String)))
  /// The summary a rewind keeps of the tail it removes. The worker sends the
  /// text with `last`, the final row the summary covers, to `reply`; it
  /// commits nothing.
  Summary(
    instructions: Option(String),
    last: Int,
    reply: process.Subject(Result(#(String, Int), String)),
  )
  /// `stage` is None until the turn's first commit.
  Turn(stage: Option(session_info.Stage))
}

pub type Run {
  Run(
    id: String,
    pid: process.Pid,
    monitor: process.Monitor,
    cancelled: Bool,
    /// The worker's copy of `cancelled`, raised with it.
    stop: Latch,
    work: Work,
    /// The call the tool gate last let start.
    started: Option(String),
    /// The tools of calls still being written when the run was cancelled.
    cut_off: List(String),
    /// Whether the session opened it (`open`): its inputs are committed.
    opened: Bool,
    /// Monotonic time of the opening commit's receipt when recording metrics.
    opened_at_us: Option(Int),
    compaction: Option(compaction.Progress),
  )
}

pub fn new_run(
  id: String,
  pid: process.Pid,
  monitor: process.Monitor,
  stop: Latch,
  work: Work,
) -> Run {
  Run(id, pid, monitor, False, stop, work, None, [], False, None, None)
}

/// the worker can check for stop even if the session actor stalls.
pub opaque type Latch {
  Latch(cells: Atomic)
}

pub fn latch() -> Latch {
  Latch(atomic.new(3))
}

fn raise(latch: Latch) -> Nil {
  atomic.put(latch.cells, 1, 1)
}

/// Cancel an auxiliary provider worker through the same latch as a turn.
pub fn cancel_call(worker: process.Pid, stop: Latch) -> Nil {
  raise(stop)
  wake(worker)
}

pub fn raised(latch: Latch) -> Bool {
  atomic.get(latch.cells, 1) == 1
}

const request_gate = 3

const max_restarts = 3

// one compare-and-swap changes both the request phase and the restart count.
const active_request = 4

const restarting_request = 7

const sealed_request = 10

pub opaque type Request {
  Request(latch: Latch, restarts: Int)
}

fn restarts(state: Int) -> Int {
  case state {
    state if state >= sealed_request -> state - sealed_request
    state if state >= restarting_request -> state - restarting_request
    state if state >= active_request -> state - active_request
    _ -> state
  }
}

fn active_request_state(state: Int) -> Bool {
  state >= active_request && state < restarting_request
}

/// Before a request begins, or while it runs without output, a restart can
/// still fold a new message into it.
fn restartable_request_state(state: Int) -> Bool {
  state < max_restarts || active_request_state(state)
}

fn restarting_request_state(state: Int) -> Bool {
  state >= restarting_request && state < sealed_request
}

fn advance_request(latch: Latch, from: Int, to: Int) -> Bool {
  atomic.compare_exchange(latch.cells, request_gate, from, to)
}

/// provider start must see inbox changes that arrived during preparation.
/// Output seals only the request that showed it, so the turn's next request
/// can restart again.
pub fn begin_request(latch: Latch) -> Request {
  let state = atomic.get(latch.cells, request_gate)
  let restarts = restarts(state)
  case
    { state < max_restarts || state >= sealed_request }
    && restarts < max_restarts
    && !raised(latch)
  {
    True -> {
      let _advanced = advance_request(latch, state, active_request + restarts)
      Nil
    }
    False -> Nil
  }
  Request(latch, restarts)
}

pub fn request_restartable(run: Run) -> Bool {
  case run.work {
    Turn(..) ->
      !run.cancelled
      && !raised(run.stop)
      && restartable_request_state(atomic.get(run.stop.cells, request_gate))
    _ -> False
  }
}

pub fn restart_request(run: Run) -> Nil {
  use <- bool.guard(!request_restartable(run), Nil)
  let state = atomic.get(run.stop.cells, request_gate)
  case
    restartable_request_state(state)
    && advance_request(run.stop, state, restarting_request + restarts(state))
  {
    True -> send(run.pid, #(atom.create("albedo_run_restart_request")))
    False -> Nil
  }
}

pub fn restart_pending(latch: Latch) -> Bool {
  restarting_request_state(atomic.get(latch.cells, request_gate))
}

/// a stopped helper can still have output in flight when its replacement starts.
pub fn claim_request(request: Request, visible: fn() -> Bool) -> Bool {
  let Request(latch, generation) = request
  let state = atomic.get(latch.cells, request_gate)
  use <- bool.guard(
    restarts(state) != generation || restarting_request_state(state),
    False,
  )
  case active_request_state(state) {
    True -> {
      let next = case visible() {
        True -> sealed_request + generation
        False -> generation
      }
      advance_request(latch, state, next) && !raised(latch)
    }
    False -> !raised(latch)
  }
}

pub fn take_request_restart(latch: Latch) -> Bool {
  use <- bool.guard(raised(latch), False)
  let state = atomic.get(latch.cells, request_gate)
  case restarting_request_state(state) {
    True -> advance_request(latch, state, state - restarting_request + 1)
    False -> False
  }
}

pub fn select_restart(
  selector: process.Selector(payload),
  restarted: payload,
) -> process.Selector(payload) {
  process.select_record(
    selector,
    tag: atom.create("albedo_run_restart_request"),
    fields: 0,
    mapping: fn(_) { restarted },
  )
}

/// End the running turn without user-facing output once this step's tool
/// calls finish. False when no turn runs, or when `only` names another one.
/// A turn that `waits` for an answer still does when another cell of the step
/// only ends it quietly.
pub fn quiet(activity: Activity, only: Option(String), waits: Bool) -> Bool {
  case activity {
    Running(Run(work: Turn(..), id:, stop:, ..))
      if only == None || only == Some(id)
    -> {
      atomic.put(stop.cells, 2, case waits || waiting(stop) {
        True -> 2
        False -> 1
      })
      True
    }
    _ -> False
  }
}

/// Clear the quiet slot before continuing onto another step, so a steering
/// input or `Stopping` hook leaves the next step free to continue or reply.
pub fn unquiet(latch: Latch) -> Nil {
  atomic.put(latch.cells, 2, 0)
}

/// Whether the session let this step end without user-facing output.
pub fn quieted(latch: Latch) -> Bool {
  atomic.get(latch.cells, 2) != 0
}

/// Whether the step ended the turn to wait for an answer, so output the model
/// has not read must not keep it going.
pub fn waiting(latch: Latch) -> Bool {
  atomic.get(latch.cells, 2) == 2
}

/// Tell a run's worker its cancel latch went up, so a worker waiting on its
/// provider wakes for it instead of polling the latch.
fn wake(worker: process.Pid) -> Nil {
  send(worker, #(atom.create("albedo_run_stop")))
}

/// `selector`, also answering `stopped` once the session raised this
/// worker's latch: the cancel that raises it also wakes the worker.
pub fn select_stop(
  selector: process.Selector(payload),
  stopped: payload,
) -> process.Selector(payload) {
  process.select_record(
    selector,
    tag: atom.create("albedo_run_stop"),
    fields: 0,
    mapping: fn(_) { stopped },
  )
}

/// Lets a turn's worker begin: the inputs it answers are committed, and
/// `upper` is the transcript's newest seq right after that commit. Returns
/// the run marked opened.
pub fn open(run: Run, upper: Int) -> Run {
  open_run(run.pid, upper)
  Run(..run, opened: True)
}

fn open_run(worker: process.Pid, upper: Int) -> Nil {
  send(worker, #(atom.create("albedo_run_open"), upper))
}

/// Send a bare record the worker selects by its tag.
fn send(worker: process.Pid, message: message) -> Nil {
  let _sent = erlang_send(worker, message)
  Nil
}

@external(erlang, "erlang", "send")
fn erlang_send(worker: process.Pid, message: message) -> message

/// The boundary the session opened this worker's turn at; None once its latch
/// went up first.
pub fn await_open(stop: Latch) -> Option(Int) {
  let opened =
    process.new_selector()
    |> process.select_record(
      tag: atom.create("albedo_run_open"),
      fields: 1,
      mapping: fn(message) {
        decode.run(message, decode.at([1], decode.int))
        |> option.from_result
      },
    )
    |> select_stop(None)
    |> process.selector_receive_forever
  case raised(stop) {
    True -> None
    False -> opened
  }
}

pub type Activity {
  Resting
  /// Idle after a restart that found an unfinished turn it did not resume.
  Interrupted
  Running(Run)
}

pub type Admission {
  Start
  Queue
  Reject(Rejection)
}

pub type Rejection {
  Oversized
}

/// The most rows one batch takes from the inbox, and the most bytes they may
/// store: the rest wait there for the next step or turn.
const batch_rows = 64

const batch_bytes = 33_554_432

/// Whether a row read this way starts a turn while the session rests.
fn starts(delivery: mail_value.Delivery) -> Bool {
  case delivery {
    mail_value.Steer | mail_value.AfterTurn | mail_value.Alone -> True
    mail_value.NextTurn | mail_value.Attach -> False
  }
}

/// Whether a waiting row is a person's prompt rather than an automatic wake
/// (mail, webhook, external event, or background job).
fn human_input(row: Queued) -> Bool {
  case row.kind {
    mail_value.Input(mail_value.Typed)
    | mail_value.Input(mail_value.Continued)
    | mail_value.Input(mail_value.Editor) -> True
    _ -> False
  }
}

/// Whether one of these waiting rows starts a turn.
pub fn starts_turn(queued: List(Queued)) -> Bool {
  list.any(queued, fn(row) { starts(row.delivery) })
}

/// While halted on a safety refusal, only a person's prompt starts a turn.
pub fn starts_turn_while_halted(queued: List(Queued)) -> Bool {
  list.any(queued, fn(row) { starts(row.delivery) && human_input(row) })
}

/// The rows a new turn starts with. A row read alone takes its turn by
/// itself, and what waits ahead of one goes without it. A batch the bounds cut
/// short of any row that starts a turn takes the first such row too. Rows that
/// only ride along go ahead of the rows that start the turn, so what started
/// it is the last thing the model reads; each group keeps its queue order.
pub fn opening(queued: List(Queued)) -> List(Queued) {
  let taken = case queued {
    [Queued(delivery: mail_value.Alone, ..) as first, ..] -> [first]
    _ ->
      list.take_while(queued, fn(row) { row.delivery != mail_value.Alone })
      |> bounded_batch
  }
  let first_starter = list.find(queued, fn(row) { starts(row.delivery) })
  let rows = case starts_turn(taken), first_starter {
    False, Ok(Queued(delivery: mail_value.Alone, ..) as alone) -> [alone]
    False, Ok(row) -> list.append(taken, [row])
    _, _ -> taken
  }
  let #(starting, along) =
    list.partition(rows, fn(row) { starts(row.delivery) })
  list.append(along, starting)
}

/// cap from the oldest event or a busy channel can keep pushing the turn back.
pub fn opening_delay(rows: List(Queued), now: Int, cap: Int) -> Int {
  let starters = list.filter(rows, fn(row) { starts(row.delivery) })
  let #(earliest, latest) = case
    list.try_fold(starters, #(now, now), fn(acc, row) {
      use until <- result.map(option.to_result(row.event_until, Nil))
      #(int.min(acc.0, row.created_at), int.max(acc.1, until))
    })
  {
    Ok(window) -> window
    Error(Nil) -> #(now, now)
  }
  int.clamp(int.min(earliest + cap, latest) - now, 0, cap)
}

/// The rows that join the running turn at its next step, in queue order:
/// none for a turn read alone, which nothing joins.
pub fn steering(queued: List(Queued), exclusive: Bool) -> List(String) {
  list.map(steering_rows(queued, exclusive), fn(row) { row.id })
}

/// `steering`, without the rows that never start a turn. A step that has
/// nothing to hand them with leaves those waiting, as a resting session
/// does.
pub fn steering_starters(
  queued: List(Queued),
  exclusive: Bool,
) -> List(String) {
  list.filter(queued, fn(row) { starts(row.delivery) })
  |> steering_rows(exclusive)
  |> list.map(fn(row) { row.id })
}

/// Rows that joined a running turn at a step: when their commit was
/// written, and each committed row with whether it only rides along (`rides`).
pub type Joined =
  #(Int, List(#(transcript.Entry, Bool)))

/// Whether a submission is something the daemon tells the model in passing
/// (a note, a shell command's receipt, a finished job) and not words that
/// ask for an answer.
pub fn rides(submission: Submission) -> Bool {
  case submission.source {
    submitted.Note(_) | submitted.Shell(_) | submitted.JobWake -> True
    submitted.Chat
    | submitted.Scheduled
    | submitted.Mail(..)
    | submitted.IsolatedEvent(_)
    | submitted.Continue
    | submitted.Acp -> False
  }
}

pub fn event_steers(queued: List(Queued)) -> Bool {
  list.any(steering_rows(queued, False), fn(row) { row.event_until != None })
}

fn steering_rows(queued: List(Queued), exclusive: Bool) -> List(Queued) {
  case exclusive {
    True -> []
    False ->
      list.filter(queued, fn(row) {
        case row.delivery {
          mail_value.Steer | mail_value.NextTurn | mail_value.Attach -> True
          mail_value.AfterTurn | mail_value.Alone -> False
        }
      })
      |> bounded_batch
  }
}

/// The rows a resting session writes into its transcript at once.
pub fn attached(queued: List(Queued)) -> List(String) {
  list.filter(queued, fn(row) { row.delivery == mail_value.Attach })
  |> bounded_batch
  |> list.map(fn(row) { row.id })
}

/// The rows a session that moved away writes into its transcript, for whoever
/// reads it there: everything that never starts a turn. The dispatcher settles
/// the rest.
pub fn left_behind(queued: List(Queued)) -> List(String) {
  list.filter(queued, fn(row) { !starts(row.delivery) })
  |> bounded_batch
  |> list.map(fn(row) { row.id })
}

/// The leading rows within `batch_rows` and `batch_bytes`, up to the first
/// row that does not fit; the first row is always taken.
fn bounded_batch(queued: List(Queued)) -> List(Queued) {
  bounded_from(queued, [], 0, 0)
}

fn bounded_from(
  queued: List(Queued),
  taken: List(Queued),
  count: Int,
  bytes: Int,
) -> List(Queued) {
  case queued {
    [row, ..rest]
      if count == 0 || count < batch_rows && bytes + row.bytes <= batch_bytes
    -> bounded_from(rest, [row, ..taken], count + 1, bytes + row.bytes)
    _ -> list.reverse(taken)
  }
}

/// Whether `submission` may be admitted, and whether it starts a turn now or
/// waits in the inbox for one.
pub fn admit(activity: Activity, submission: Submission) -> Admission {
  case
    submitted.bounded(submission),
    starts(submitted.delivery(submission.source)),
    activity
  {
    False, _, _ -> Reject(Oversized)
    True, True, Resting | True, True, Interrupted -> Start
    True, _, _ -> Queue
  }
}

/// Whether these submissions form an ACP turn, which cannot be steered.
pub fn exclusive(members: List(Submission)) -> Bool {
  list.any(members, fn(submission) { submission.source == submitted.Acp })
}

/// A single external event can have its own answer, with no steering.
pub fn isolated_event(members: List(Submission)) -> Option(String) {
  case members {
    [Submission(source: submitted.IsolatedEvent(id), ..)] -> Some(id)
    _ -> None
  }
}

/// The inbox rows these submissions deliver, for the commit that writes
/// them. A person's input is stored under its operation id; one saved before
/// it carried its own id has only that.
pub fn letters(submissions: List(Submission)) -> List(String) {
  list.filter_map(submissions, letter_id)
}

fn letter_id(submission: Submission) -> Result(String, Nil) {
  case submission.source {
    submitted.Mail(id, _) | submitted.IsolatedEvent(id) -> Ok(id)
    _ ->
      option.or(submission.submission_id, submission.operation_id)
      |> option.to_result(Nil)
  }
}

pub fn without_letters(
  submissions: List(Submission),
  ids: List(String),
) -> List(Submission) {
  use <- bool.guard(ids == [], submissions)
  let removed = set.from_list(ids)
  list.filter(submissions, fn(submission) {
    case letter_id(submission) {
      Ok(id) -> !set.contains(removed, id)
      Error(Nil) -> True
    }
  })
}

/// Whether row `id` is among these submissions.
pub fn holds_letter(submissions: List(Submission), id: String) -> Bool {
  list.contains(letters(submissions), id)
}

pub fn running(activity: Activity) -> Option(Run) {
  case activity {
    Running(run) -> Some(run)
    Resting | Interrupted -> None
  }
}

/// The active run, when `id` names it. Durable writes from a cancelled run
/// still land: its completed tool results happened.
pub fn owner(activity: Activity, id: String) -> Option(Run) {
  case activity {
    Running(run) if run.id == id -> Some(run)
    _ -> None
  }
}

/// Whether `id` may still publish or take queued input: its run is active and
/// nobody asked it to stop.
pub fn live(activity: Activity, id: String) -> Bool {
  case owner(activity, id) {
    Some(run) -> !run.cancelled
    None -> False
  }
}

/// Also raises the worker's latch, so the two copies cannot disagree.
/// `cut_off` names the tools of calls the model was still writing.
pub fn cancel(activity: Activity, cut_off: List(String)) -> Activity {
  case running(activity) {
    Some(run) if !run.cancelled -> {
      raise(run.stop)
      wake(run.pid)
      Running(Run(..run, cancelled: True, cut_off:))
    }
    Some(_) | None -> activity
  }
}

/// Record that the tool gate let `call_id` start.
pub fn started(activity: Activity, id: String, call_id: String) -> Activity {
  case owner(activity, id) {
    Some(run) -> Running(Run(..run, started: Some(call_id)))
    None -> activity
  }
}

/// Record the stage a run's worker committed.
pub fn committed(
  activity: Activity,
  id: String,
  stage: session_info.Stage,
) -> Activity {
  case owner(activity, id) {
    Some(Run(work: Turn(..), ..) as run) ->
      Running(Run(..run, work: Turn(Some(stage)), compaction: None))
    _ -> activity
  }
}

/// Apply live progress only to the worker that still owns this run.
pub fn progress(
  activity: Activity,
  id: String,
  update: compaction.ProgressUpdate,
  now: Int,
) -> Activity {
  case owner(activity, id) {
    Some(run) if !run.cancelled ->
      Running(
        Run(..run, compaction: step_compaction(run.compaction, update, now)),
      )
    _ -> activity
  }
}

fn step_compaction(
  current: Option(compaction.Progress),
  update: compaction.ProgressUpdate,
  now: Int,
) -> Option(compaction.Progress) {
  case update, current {
    compaction.CompactionStarted(strategy), _ ->
      Some(compaction.Progress(strategy, compaction.Preparing, 0, None, 0, now))
    compaction.StageStarted(stage, total), Some(progress) ->
      Some(compaction.Progress(..progress, stage:, completed: 0, total:))
    compaction.StepCompleted, Some(progress) -> {
      let completed = progress.completed + 1
      Some(
        compaction.Progress(..progress, completed: case progress.total {
          Some(total) -> int.min(total, completed)
          None -> completed
        }),
      )
    }
    compaction.CallStarted, Some(progress) ->
      Some(compaction.Progress(..progress, active: progress.active + 1))
    compaction.CallFinished, Some(progress) ->
      Some(
        compaction.Progress(..progress, active: int.max(0, progress.active - 1)),
      )
    _, None -> None
  }
}

pub fn clear_compaction(activity: Activity, id: String) -> Activity {
  case owner(activity, id) {
    Some(run) -> Running(Run(..run, compaction: None))
    None -> activity
  }
}

/// The stage a finished run leaves in the ledger.
pub fn final_stage(run: Run, outcome: Result(a, e)) -> session_info.Stage {
  case outcome, run.cancelled {
    Ok(_), False -> session_info.Idle
    _, _ -> session_info.Interrupted
  }
}

/// Covered user operations carried by these durable inputs.
pub fn operations(submissions: List(Submission)) -> List(String) {
  list.filter_map(submissions, fn(submission) {
    option.to_result(submission.operation_id, Nil)
  })
}
