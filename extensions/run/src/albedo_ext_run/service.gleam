//// Session-owned job observations, explicit process-group stops, and what
//// jobs printed: the kernel's job book (finished jobs too) and pages of one
//// job's output.

import albedo_clock
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_wire/common
import albedo_wire/run as wire
import albedo_wire_operations as ops
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bool
import gleam/dict.{type Dict}
import gleam/http.{Get}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

pub fn operation() -> client_api.Operation {
  client_api.Operation(..client_api.operation(ops.op_list_jobs), path: [
    #("session_id", common.BindingSession("/id")),
  ])
}

fn failure(error: command.StateError) -> api.Failure {
  case error {
    command.SessionUnavailable ->
      api.Failure(404, "session_not_found", "session was not found")
    command.JobNotFound -> api.Failure(404, "job_not_found", "job not found")
    command.OutputLost(detail) ->
      api.Failure(
        409,
        "output_lost",
        command.state_error_text(command.OutputLost(detail)),
      )
    command.Other(detail) -> api.Failure(503, "job_operation_failed", detail)
  }
}

/// The longest quiet-cell code preview placed in a job page row's detail.
const code_preview_limit = 400

const code_preview_lines = 6

fn refusal(failure: kernel.JobFailure) -> command.StateError {
  case failure {
    kernel.NoSuchJob -> command.JobNotFound
    kernel.OutputLost(why) -> command.OutputLost(why)
    kernel.Rejected(why) | kernel.Unavailable(why) -> command.Other(why)
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let book = daemon.kernel_jobs
  let path = job_path(path)
  let selected = api.route("run", req.method, path)
  // Output query parameters were accepted even for a wrong verb, which
  // gets a 405 after the query has been checked.
  let query_route =
    result.lazy_or(selected, fn() { api.route("run", Get, path) })
  use parameters <- result.try(case query_route {
    Ok(route) -> api.route_query(req, route)
    Error(_) -> api.parameters(req, [])
  })
  case selected {
    Ok(router.ListJobs(id)) -> list_jobs(daemon, id)
    Ok(router.StopJob(id, job)) -> {
      use _ <- result.try(api.empty_body(req))
      use _ <- result.try(
        daemon.session_state(id).state(command.KernelStopJob(job))
        |> result.map_error(failure),
      )
      let _notified =
        daemon.inbox.post(
          daemon.storage,
          input.note(
            id,
            "jobs",
            "stopped background job " <> job,
            "<system-note>background job "
              <> job
              <> " was stopped</system-note>",
          ),
        )
      Ok(api.reply(200, wire.encode_job_stop(wire.JobStop(job))))
    }
    Ok(router.ListRecentJobs(id)) -> {
      use attached <- result.try(attached_kernel(daemon, id))
      use jobs <- result.try(
        book.list(id, attached)
        |> result.map_error(fn(error) { failure(refusal(error)) }),
      )
      Ok(api.reply(
        200,
        wire.encode_job_record_collection(
          wire.JobRecordCollection(list.map(jobs, kernel.wire_record)),
        ),
      ))
    }
    Ok(router.ReadJobOutput(id, job)) -> {
      use query <- result.try(api.decode_query_fields(
        parameters,
        params.decode_read_job_output_query,
      ))
      use <- bool.guard(
        option.unwrap(query.offset, 0) > 9_007_199_254_740_991,
        Error(api.invalid("query integer is outside its allowed range")),
      )
      use attached <- result.try(attached_kernel(daemon, id))
      use page <- result.try(
        book.read(id, attached, job, query.offset, query.limit)
        |> result.map_error(fn(error) { failure(refusal(error)) }),
      )
      Ok(api.reply(200, kernel.page_json(page)))
    }
    Error(router.MethodNotAllowed(methods)) ->
      Ok(api.allow(methods, "unsupported job method"))
    _ -> Error(api.Failure(404, "not_found", "job resource not found"))
  }
}

fn list_jobs(
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use declared_actions <- result.try(
    actions(id)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  let now_ms = albedo_clock.system_ms()
  use #(jobs, live_job_count) <- result.try(
    case daemon.session_state(id).state(command.KernelJobs) {
      Ok(command.RunningJobs(jobs, live_job_count)) ->
        Ok(#(jobs, live_job_count))
      Ok(_) -> Error(unexpected_observation())
      Error(error) -> Error(failure(error))
    },
  )
  let cell_ids =
    list.filter_map(jobs, fn(job) {
      case job.kind {
        "cell" -> Ok(job.id)
        _ -> Error(Nil)
      }
    })
  let quiet_cells = case cell_ids {
    [] -> dict.new()
    _ ->
      case attached_kernel(daemon, id) {
        Ok(attached) ->
          quiet_cell_sources(daemon.kernel_jobs, id, attached, cell_ids)
        Error(_) -> dict.new()
      }
  }
  let count =
    option.lazy_unwrap(live_job_count, fn() {
      list.count(jobs, fn(job) { job.parent_id == None })
    })
  let observed =
    wire.encode_job_collection(wire.JobCollection(
      items: list.map(jobs, kernel.wire_job),
      live_job_count: count,
      page: descriptor(declared_actions, jobs, count, quiet_cells, now_ms),
    ))
  Ok(api.reply(200, observed))
}

fn unexpected_observation() -> api.Failure {
  api.Failure(
    500,
    "invalid_job_observation",
    "unexpected job observation shape",
  )
}

/// The session's attached kernel, read from the actor; the job book is then
/// read here, so a read that waits on the kernel never holds the session up.
fn attached_kernel(
  daemon: extension.Daemon,
  id: String,
) -> Result(Option(kernel.Kernel), api.Failure) {
  case daemon.session_state(id).state(command.KernelRead) {
    Ok(command.AttachedKernel(attached)) -> Ok(attached)
    Ok(_) -> Error(unexpected_observation())
    Error(error) -> Error(failure(error))
  }
}

fn quiet_cell_sources(
  book: kernel.Jobs,
  id: String,
  attached: Option(kernel.Kernel),
  cell_ids: List(String),
) -> Dict(String, Option(String)) {
  case attached {
    None -> dict.new()
    Some(_) ->
      list.filter_map(cell_ids, fn(cell_id) {
        case book.read(id, attached, cell_id, None, 4) {
          Ok(page) if page.job.bytes == 0 -> Ok(#(cell_id, page.source))
          _ -> Error(Nil)
        }
      })
      |> dict.from_list
  }
}

/// Minute-granularity elapsed label for a running job (`<1 min`, `26 min`,
/// `1 h 12 min`), or `""` when its start time is unknown.
pub fn format_running(started_at: Int, now_ms: Int) -> String {
  use <- bool.guard(when: started_at <= 0, return: "")
  let elapsed_ms = int.max(0, now_ms - started_at)
  let minutes = elapsed_ms / 60_000
  use <- bool.guard(when: minutes < 1, return: "<1 min")
  use <- bool.lazy_guard(when: minutes < 60, return: fn() {
    int.to_string(minutes) <> " min"
  })
  let hours = minutes / 60
  let rest = minutes % 60
  case rest {
    0 -> int.to_string(hours) <> " h"
    _ -> int.to_string(hours) <> " h " <> int.to_string(rest) <> " min"
  }
}

/// A short bounded preview of a quiet cell's source (up to 6 lines and 400
/// scalars) for the `/jobs` page row detail.
fn code_preview(source: String) -> String {
  let lines = string.split(source, "\n")
  let kept = list.take(lines, code_preview_lines)
  let snippet = string.join(kept, "\n") |> string.trim_end
  let truncated = case list.length(lines) > code_preview_lines {
    True -> snippet <> "\n…"
    False -> snippet
  }
  api.scalar_prefix(truncated, code_preview_limit)
}

pub fn descriptor(
  declared_actions: client_api.Actions,
  jobs: List(kernel.Job),
  count: Int,
  quiet_cells: Dict(String, Option(String)),
  now_ms: Int,
) -> common.PageDescriptor {
  let ordered = order_jobs(jobs)
  client_api.page(
    title: "jobs",
    summary: case count {
      1 -> "1 background job running"
      count -> int.to_string(count) <> " background jobs running"
    },
    empty_state: "no background jobs running",
    glance: None,
    actions: declared_actions,
    rows: list.map(ordered, fn(job) {
      let title = case job.command {
        "" -> "job " <> job.id
        cmd -> cmd
      }
      let pid = case job.pid {
        Some(p) -> " · pid " <> int.to_string(p)
        None -> ""
      }
      let prefix = case job.parent_id {
        Some(_) -> "  └ "
        None -> ""
      }
      let elapsed = format_running(job.started_at, now_ms)
      let elapsed_tag = case elapsed {
        "" -> ""
        s -> " · " <> s
      }
      common.PageRow(
        id: job.id,
        text: api.scalar_prefix(prefix <> title <> pid <> elapsed_tag, 4096),
        badge: None,
        tone: common.PageRowToneActive,
        detail: Some(row_detail(job, pid, elapsed, ordered, quiet_cells, now_ms)),
        resource: json.null(),
      )
    }),
  )
}

fn row_detail(
  job: kernel.Job,
  pid: String,
  elapsed: String,
  all_jobs: List(kernel.Job),
  quiet_cells: Dict(String, Option(String)),
  now_ms: Int,
) -> String {
  let running = case elapsed {
    "" -> "running"
    s -> "running " <> s
  }
  let head = running <> " · " <> job.kind <> pid
  let children = cell_children_detail(job, all_jobs, now_ms)
  let quiet = case dict.get(quiet_cells, job.id) {
    Ok(maybe_source) -> {
      let waiting = "\n\n(・ω・)ﾉ waiting for output…"
      case maybe_source {
        Some(source) ->
          case string.trim(source) {
            "" -> waiting
            _ -> waiting <> "\n\n```python\n" <> code_preview(source) <> "\n```"
          }
        None -> waiting
      }
    }
    Error(_) -> ""
  }
  head <> children <> quiet
}

fn cell_children_detail(
  job: kernel.Job,
  all_jobs: List(kernel.Job),
  now_ms: Int,
) -> String {
  use <- bool.guard(when: job.kind != "cell", return: "")
  let kids =
    list.filter(all_jobs, fn(child) { child.parent_id == Some(job.id) })
  case kids {
    [] -> ""
    _ -> {
      let lines =
        list.take(kids, 3)
        |> list.map(fn(child) {
          let child_title = case child.command {
            "" -> "job " <> child.id
            cmd -> cmd
          }
          let child_elapsed = case format_running(child.started_at, now_ms) {
            "" -> "running"
            elapsed -> "running " <> elapsed
          }
          "↳ " <> child_title <> " · " <> child_elapsed
        })
      let extra = case list.length(kids) > 3 {
        True -> ["… +" <> int.to_string(list.length(kids) - 3) <> " more"]
        False -> []
      }
      "\n" <> string.join(list.append(lines, extra), "\n")
    }
  }
}

fn order_jobs(jobs: List(kernel.Job)) -> List(kernel.Job) {
  let ids = list.map(jobs, fn(j) { j.id })
  let roots =
    list.filter(jobs, fn(j) {
      !list.contains(ids, option.unwrap(j.parent_id, ""))
    })
  list.flat_map(roots, fn(r) {
    [r, ..list.filter(jobs, fn(j) { j.parent_id == Some(r.id) })]
  })
}

fn actions(id: String) -> Result(client_api.Actions, String) {
  client_api.actions([
    client_api.Action(
      id: "stop",
      label: "stop",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Stop this background job?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_stop_job),
        path: [
          #("session_id", common.BindingLiteral(json.string(id))),
          #("job_id", common.BindingRow("/id")),
        ],
      ),
    ),
  ])
}

/// Job ids may contain literal slashes. Decode each segment once, then
/// present the whole id as one capture to the generated matcher.
fn job_path(path: List(String)) -> List(String) {
  case path {
    [root, id, collection, first, second, ..rest] -> {
      let segments = [first, second, ..rest]
      let #(parts, action) = list.split(segments, list.length(segments) - 1)
      let job =
        parts
        |> list.map(fn(part) { uri.percent_decode(part) |> result.unwrap(part) })
        |> string.join("/")
      [root, id, collection, job, ..action]
    }
    _ -> path
  }
}
