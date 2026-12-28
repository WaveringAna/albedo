//// What the SDK and extensions see of a session's Python kernel: the handle
//// a tool context and a `command.KernelRead` carry, the live background
//// jobs a `command.KernelJobs` projects, the job book and recorded processes
//// the host reads for them, and the `kernel_jobs` and `kernel_resources`
//// capabilities that carry those reads. The kernel runtime under
//// `albedo/kernel` owns the driver behind the handle and stays
//// private to core (robot-docs/extensions.md, "SDK imports and native
//// bindings").

import albedo_sdk/storage
import albedo_wire/common
import albedo_wire/run as wire
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid}
import gleam/json
import gleam/option.{type Option}

/// A session's kernel, addressed by its driver's pid. An extension passes it
/// back to the host's kernel operations and never messages it.
pub type Kernel =
  Pid

/// A live background job. A `service` job was started to keep running, so
/// nothing waits on its end. `kind` is `cell` for a backgrounded cell and
/// `command` for a program, and `parent_id` names the backgrounded cell that
/// started a command.
pub type Job {
  Job(
    id: String,
    pid: Option(Int),
    command: String,
    service: Bool,
    kind: String,
    parent_id: Option(String),
    started_at: Int,
  )
}

pub fn wire_job(job: Job) -> common.KernelJob {
  common.KernelJob(
    id: job.id,
    pid: job.pid,
    command: job.command,
    kind: case job.kind {
      "cell" -> common.KernelJobKindCell
      _ -> common.KernelJobKindCommand
    },
    parent_id: job.parent_id,
    started_at: job.started_at,
  )
}

/// The command response also permits an unavailable count.
pub fn jobs_fields(
  jobs: List(Job),
  live_job_count: Option(Int),
) -> List(#(String, json.Json)) {
  [
    #(
      "items",
      json.array(jobs, fn(job) { common.encode_kernel_job(wire_job(job)) }),
    ),
    #("live_job_count", json.nullable(live_job_count, json.int)),
  ]
}

pub type JobState {
  Running
  Exited
}

/// One job in a kernel's job book, finished jobs too. Times are wall-clock
/// milliseconds, and `bytes` is everything the job has written.
pub type JobRecord {
  JobRecord(
    id: String,
    command: String,
    state: JobState,
    exit_code: Option(Int),
    timed_out: Bool,
    service: Bool,
    kind: String,
    parent_id: Option(String),
    started_at: Int,
    ended_at: Option(Int),
    bytes: Int,
  )
}

/// The longest cell source `JobPage` carries, in Unicode scalars.
pub const max_job_source = 16_384

/// A page of a job's output: the bytes it spans, the text they hold, and
/// a backgrounded cell's bounded source.
pub type JobPage {
  JobPage(
    job: JobRecord,
    offset: Int,
    next_offset: Int,
    text: String,
    source: Option(String),
  )
}

/// Why a job book read failed.
pub type JobFailure {
  NoSuchJob
  /// The page is beyond what the kernel kept of the output.
  OutputLost(String)
  Rejected(String)
  Unavailable(String)
}

pub fn wire_record(job: JobRecord) -> wire.JobRecord {
  wire.JobRecord(
    id: job.id,
    command: job.command,
    state: case job.state {
      Running -> wire.JobRecordStateRunning
      Exited -> wire.JobRecordStateExited
    },
    exit_code: job.exit_code,
    timed_out: job.timed_out,
    service: job.service,
    kind: case job.kind {
      "cell" -> wire.JobRecordKindCell
      _ -> wire.JobRecordKindCommand
    },
    parent_id: job.parent_id,
    started_at: job.started_at,
    ended_at: job.ended_at,
    bytes: job.bytes,
  )
}

pub fn page_json(page: JobPage) -> json.Json {
  wire.encode_job_output_page(wire.JobOutputPage(
    job: wire_record(page.job),
    offset: page.offset,
    next_offset: page.next_offset,
    text: page.text,
    source: page.source,
  ))
}

/// The `kernel_jobs` capability: a session's job book, which the host reads
/// from the kernel a `command.KernelRead` hands over, or from the book a
/// released kernel saved beside the session's state when it has none, so a
/// viewer never boots one. The host falls back to the saved book only when
/// the kernel it asked stopped under it; missing output or a rejected
/// request answers as it is. Pass the session and the kernel the same
/// `KernelRead` answered for, so the capability reads the session that
/// operation checked.
pub type Jobs {
  Jobs(
    /// Every job the session's kernel knows, newest first. A kernel on
    /// another python bundle or protocol has none to show.
    list: fn(String, Option(Kernel)) -> Result(List(JobRecord), JobFailure),
    /// One page of a job's output: at most `limit` bytes (the last
    /// argument) from the byte offset, or the page that ends the output when
    /// there is none. The arguments are the session, its kernel, the job,
    /// the offset, and the limit.
    read: fn(String, Option(Kernel), String, Option(Int), Int) ->
      Result(JobPage, JobFailure),
  )
}

/// A session's recorded kernel: its pid and group, and the job groups it
/// reported, as the JSON the kernel link stores them.
pub type RecordedKernel {
  RecordedKernel(pid: Option(Int), pgid: Option(Int), groups: String)
}

/// The `kernel_events` capability: post an unsolicited event frame to a
/// session's kernel, booting one when the session keeps none. The frame is
/// persisted in the kernel's outbox and resent on reattach; a handler that
/// must report something does so with an ordinary host call of its own, never
/// an answer frame. `post` takes the session, event name, and typed JSON
/// payload; it fails when the session has no actor, is ending and so starts no
/// kernel, or the frame could not be written. Answers other sessions' IDs, so
/// it needs `Sessions` too.
pub type Events {
  Events(post: fn(String, String, json.Json) -> Result(Nil, String))
}

/// An `Events` that reaches no kernel: every post is the error. For a host
/// that has none to offer, as a test's startup.
pub fn no_events() -> Events {
  Events(post: fn(_, _, _) { Error("this host posts no kernel events") })
}

/// The `kernel_resources` capability: where sessions' processes run, as the
/// daemon last recorded them.
pub type Resources {
  Resources(
    /// Every session's recorded kernel, keyed by session ID, live records
    /// over staged ones. It answers other sessions' IDs, so the handle's
    /// extension must declare `Sessions` too.
    recorded: fn(storage.Storage) ->
      Result(Dict(String, RecordedKernel), String),
  )
}
