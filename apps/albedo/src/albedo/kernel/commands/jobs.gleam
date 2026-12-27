//// The kernel's own book of jobs: every job its run plugin still knows, the
//// finished ones too, and pages of what they printed. The daemon asks the
//// kernel each time and keeps nothing, so the book is as long-lived as the
//// kernel's retained output; a released kernel's book is read from the file
//// it saved beside its state. Extensions read it through the `kernel_jobs`
//// capability `capability` builds (`sdk/kernel.Jobs`).

import albedo/kernel.{type Kernel}
import albedo/kernel/driver
import albedo/kernel/execution/job_window
import albedo/kernel/execution/state_file
import albedo_bytes/scalars
import albedo_sdk/kernel.{
  type JobFailure, type JobPage, type JobRecord, Exited, JobPage, JobRecord,
  NoSuchJob, OutputLost, Rejected, Running, Unavailable,
} as sdk_kernel
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

fn parse_state(name: String) -> Result(sdk_kernel.JobState, Nil) {
  case name {
    "running" -> Ok(Running)
    "exited" -> Ok(Exited)
    _ -> Error(Nil)
  }
}

fn ask_list(kernel: Kernel) -> Result(String, String) {
  driver.job_list(kernel)
}

fn ask_read(
  kernel: Kernel,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(String, String) {
  driver.job_read(kernel, id, offset, limit)
}

/// A kernel on another python bundle or protocol ends its link on a frame it
/// does not know, so it is never asked: it has no job book to show.
fn knows_the_book(attached: Kernel) -> Bool {
  case kernel.stale(attached) {
    Some(kernel.Bundle) | Some(kernel.Protocol) -> False
    _ -> True
  }
}

/// Every job the kernel knows, newest first; none for a kernel that does not
/// know the job book yet.
fn list(kernel: Kernel) -> Result(List(JobRecord), JobFailure) {
  use <- bool.guard(!knows_the_book(kernel), Ok([]))
  use reply <- result.try(ask_list(kernel) |> result.map_error(Unavailable))
  decode_reply(reply, {
    use jobs <- decode.field("jobs", decode.list(record()))
    decode.success(jobs)
  })
}

/// One page of a job's output, at most `limit` bytes from `offset`, or the
/// page that ends the output when there is no offset.
fn read(
  kernel: Kernel,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(JobPage, JobFailure) {
  use <- bool.guard(
    !knows_the_book(kernel),
    Error(Unavailable(
      "this kernel predates the job book; it is replaced when its session is idle",
    )),
  )
  use reply <- result.try(
    ask_read(kernel, id, offset, limit) |> result.map_error(Unavailable),
  )
  decode_reply(reply, {
    use job <- decode.field("job", record())
    use offset <- decode.field("offset", decode.int)
    use next_offset <- decode.field("next_offset", decode.int)
    use text <- decode.field("text", decode.string)
    use source <- decode.optional_field(
      "source",
      None,
      decode.optional(decode.string),
    )
    decode.success(JobPage(job, offset, next_offset, text, bound_source(source)))
  })
}

/// A reply's fields when it says `ok`, else the failure it names.
fn decode_reply(
  reply: String,
  fields: decode.Decoder(a),
) -> Result(a, JobFailure) {
  let outcome = {
    use ok <- decode.field("ok", decode.bool)
    case ok {
      True -> decode.then(fields, fn(value) { decode.success(Ok(value)) })
      False -> {
        use code <- decode.optional_field("code", "failed", decode.string)
        use error <- decode.optional_field("error", "", decode.string)
        decode.success(Error(refusal(code, error)))
      }
    }
  }
  json.parse(reply, outcome)
  |> result.replace_error(Unavailable("the kernel answered unexpectedly"))
  |> result.flatten
}

fn refusal(code: String, error: String) -> JobFailure {
  case code {
    "not_found" -> NoSuchJob
    "lost" -> OutputLost(error)
    "invalid" -> Rejected(error)
    _ -> Unavailable(error)
  }
}

/// The finished jobs a released kernel saved beside the session's state,
/// newest first: what the routes show while no kernel is attached, so a
/// viewer never boots one.
fn saved_list(
  home: String,
  session: String,
) -> Result(List(JobRecord), JobFailure) {
  use saved <- result.map(saved(home, session))
  list.map(saved, fn(job) { job.record })
}

/// A page of a saved job's output, cut exactly as the kernel's read_window
/// cuts a finished job's.
fn saved_read(
  home: String,
  session: String,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(JobPage, JobFailure) {
  use saved <- result.try(saved(home, session))
  use job <- result.try(
    list.find(saved, fn(job) { job.record.id == id })
    |> result.replace_error(NoSuchJob),
  )
  case
    job_window.read(
      job.spill,
      job.spilled,
      job.record.bytes,
      job.tail,
      offset,
      limit,
    )
  {
    Ok(#(start, end, text)) ->
      Ok(JobPage(job.record, start, end, text, job.source))
    Error(_) -> Error(OutputLost("requested output was not retained"))
  }
}

fn bound_source(source: Option(String)) -> Option(String) {
  option.map(source, scalars.take(_, sdk_kernel.max_job_source))
}

type Saved {
  Saved(
    record: JobRecord,
    spill: Option(String),
    spilled: Int,
    tail: Option(BitArray),
    source: Option(String),
  )
}

fn saved(home: String, session: String) -> Result(List(Saved), JobFailure) {
  case state_file.path(home, session) {
    None -> Ok([])
    Some(path) -> read_saved(path)
  }
}

fn read_saved(state_path: String) -> Result(List(Saved), JobFailure) {
  let job = {
    use record <- decode.then(record())
    use spill <- decode.field("spill", decode.optional(decode.string))
    use spilled <- decode.field("spilled", decode.int)
    use tail <- decode.field("tail", decode.optional(decode.string))
    use source <- decode.optional_field(
      "source",
      None,
      decode.optional(decode.string),
    )
    decode.success(Saved(
      record,
      spill,
      spilled,
      option.then(tail, fn(text) {
        bit_array.base64_decode(text) |> option.from_result
      }),
      bound_source(source),
    ))
  }
  json.parse(
    job_window.listing(state_path),
    decode.at(["jobs"], decode.list(job)),
  )
  |> result.replace_error(Unavailable("the saved job book is unreadable"))
}

fn record() -> decode.Decoder(JobRecord) {
  use id <- decode.field("id", decode.string)
  use command <- decode.field("command", decode.string)
  use state_name <- decode.field("state", decode.string)
  let state = parse_state(state_name) |> result.unwrap(Running)
  use exit_code <- decode.field("exit_code", decode.optional(decode.int))
  use timed_out <- decode.field("timed_out", decode.bool)
  use service <- decode.field("service", decode.bool)
  use kind <- decode.optional_field("kind", "command", decode.string)
  use parent_id <- decode.optional_field(
    "parent_id",
    None,
    decode.optional(decode.string),
  )
  use started_at <- decode.field("started_at", decode.int)
  use ended_at <- decode.field("ended_at", decode.optional(decode.int))
  use bytes <- decode.field("bytes", decode.int)
  decode.success(JobRecord(
    id,
    command,
    state,
    exit_code,
    timed_out,
    service,
    kind,
    parent_id,
    started_at,
    ended_at,
    bytes,
  ))
}

/// The `kernel_jobs` capability over `home`'s saved job books.
pub fn capability(home: String) -> sdk_kernel.Jobs {
  sdk_kernel.Jobs(
    list: fn(session, attached) {
      case attached {
        Some(kernel) ->
          from_book(kernel, fn() { list(kernel) }, fn() {
            saved_list(home, session)
          })
        None -> saved_list(home, session)
      }
    },
    read: fn(session, attached, job, offset, limit) {
      case attached {
        Some(kernel) ->
          from_book(kernel, fn() { read(kernel, job, offset, limit) }, fn() {
            saved_read(home, session, job, offset, limit)
          })
        None -> saved_read(home, session, job, offset, limit)
      }
    },
  )
}

/// `live`, or the saved book once the kernel it asked stopped under it: a
/// release saves the book before it stops the kernel.
fn from_book(
  attached: Kernel,
  live: fn() -> Result(a, JobFailure),
  saved: fn() -> Result(a, JobFailure),
) -> Result(a, JobFailure) {
  case live() {
    Error(Unavailable(_)) as failed ->
      case kernel.alive(attached) {
        True -> failed
        False -> saved()
      }
    answered -> answered
  }
}
