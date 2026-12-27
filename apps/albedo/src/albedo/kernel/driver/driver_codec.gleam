//// Pure frame decoding, observation summary math, log-tail extraction, and
//// cell/host formatting helpers shared by `albedo/kernel/driver`.

import albedo/kernel/process/native
import albedo/kernel/process/recovery
import albedo/kernel/process/supervision.{type Proc, type Remote}
import albedo/kernel/protocol/cell_status.{type CellStatus}
import albedo/kernel/protocol/cell_title
import albedo/kernel/protocol/frame as kernel_frame
import albedo/kernel/protocol/wire
import albedo_bytes/scalars
import albedo_bytes/term
import albedo_bytes/text
import albedo_file
import albedo_json
import albedo_protect
import albedo_sdk/kernel.{type Job, Job}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

/// Bytes of kernel.log a failed boot reports.
const log_tail_bytes = 2000

@internal
pub type BackgroundCellItem {
  BackgroundCellItem(id: String, command: String, started_at: Int)
}

@internal
pub type RemoteJobItem {
  RemoteJobItem(
    id: String,
    command: String,
    service: Bool,
    cell: Option(String),
    started: Int,
  )
}

@internal
pub type RunningCellSummary {
  RunningCellSummary(id: String, title: String, started_at: Int)
}

@internal
pub type ObservationSummary {
  ObservationSummary(
    live_job_count: Int,
    job_ids: List(String),
    running_jobs: List(Job),
    awaited_remote_jobs: Int,
  )
}

@internal
pub type TrackAction {
  AddGroup(id: String, group: Proc)
  RemoveGroup(id: String)
  LogJobCleanupFailed(id: String, cleanup: Dynamic)
  LogKernelCleanupFailed(failures: Dynamic)
  NoTrack
}

@internal
pub type JobStopAnswer {
  JobStopped
  JobNotFoundAnswer
  JobStopFailed(String)
}

@internal
pub type JobCountsUpdate {
  JobCounts(external: Int, awaited: Int, items: List(RemoteJobItem))
  ExternalOnly(Int)
  IgnoreJobCounts
}

@internal
pub type CellsUpdate {
  CellsUpdate(
    live: Int,
    reset: Bool,
    background: List(BackgroundCellItem),
    quiescent: Bool,
    bloated: Bool,
  )
}

@internal
pub type DoneTarget {
  MatchActive
  DetachedDone
  OtherDone
}

/// A cell ended by the driver, as the wake names it.
@internal
pub type EndedCell {
  EndedCell(
    id: String,
    status: CellStatus,
    ran: Float,
    summary: String,
    why: String,
  )
}

// ---- log reading ----

/// A local kernel's stderr goes to kernel.log until its own capture starts,
/// so a traceback at startup is there and nowhere else.
@internal
pub fn read_log(
  remote: Option(Remote),
  run_dir: String,
) -> Result(String, Nil) {
  case remote {
    Some(_) -> Error(Nil)
    None ->
      case albedo_file.read(albedo_file.join(run_dir, "kernel.log")) {
        Ok(log) if log != <<>> -> Ok(log_tail(log))
        _ -> Error(Nil)
      }
  }
}

/// The line of kernel.log that says why the kernel died, when it says.
@internal
pub fn death_note(remote: Option(Remote), run_dir: String) -> Option(String) {
  case read_log(remote, run_dir) {
    Error(Nil) -> None
    Ok(tail) -> {
      let all_lines =
        lines(tail) |> list.map(string.trim) |> list.filter(fn(l) { l != "" })
      let fatal =
        list.filter(all_lines, fn(line) {
          string.contains(line, "Fatal Python error:")
          || string.contains(line, "received SIG")
        })
      case list.last(fatal), list.last(all_lines) {
        Ok(line), _ | Error(Nil), Ok(line) -> Some(scalars.take(line, 200))
        Error(Nil), Error(Nil) -> None
      }
    }
  }
}

/// Lines split at `\n`. Callers trim them, which drops a `\r` too.
fn lines(content: String) -> List(String) {
  string.split(content, "\n")
}

/// The last lines of the log that fit in the tail's bytes, as valid text.
fn log_tail(log: BitArray) -> String {
  let size = bit_array.byte_size(log)
  let tail = case size > log_tail_bytes {
    True -> {
      let cut =
        bit_array.slice(log, size - log_tail_bytes, log_tail_bytes)
        |> result.unwrap(<<>>)
      case binary_split(cut, <<"\n">>) {
        [_, rest] -> rest
        _ -> cut
      }
    }
    False -> log
  }
  case bit_array.to_string(tail) {
    Ok(decoded) -> string.trim(decoded)
    Error(Nil) -> "(kernel.log is not text)"
  }
}

// ---- observation summaries ----

/// The kernel's backgrounded cells sorted by id, then the cells kept to
/// their deadline here that the kernel did not list.
@internal
pub fn background_cells(
  from_kernel: List(BackgroundCellItem),
  running: List(RunningCellSummary),
) -> List(BackgroundCellItem) {
  let sorted = list.sort(from_kernel, fn(a, b) { string.compare(a.id, b.id) })
  let seen = list.map(sorted, fn(cell) { cell.id }) |> set.from_list
  let kept =
    running
    |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
    |> list.filter(fn(entry) { !set.contains(seen, entry.id) })
    |> list.map(fn(entry) {
      BackgroundCellItem(
        entry.id,
        case entry.title {
          "" -> "python cell"
          title -> title
        },
        entry.started_at,
      )
    })
  list.append(sorted, kept)
}

@internal
pub fn observation_summary(
  groups: Dict(String, Proc),
  external: Int,
  awaited_external: Int,
  external_jobs: List(RemoteJobItem),
  background: List(BackgroundCellItem),
) -> ObservationSummary {
  let background_ids =
    list.map(background, fn(cell) { cell.id }) |> set.from_list
  let in_background = fn(cell: Option(String)) {
    case cell {
      Some(id) -> set.contains(background_ids, id)
      None -> False
    }
  }
  let child =
    list.count(dict.values(groups), fn(group) { in_background(group.cell) })
    + list.count(external_jobs, fn(job) { in_background(job.cell) })
  let count =
    list.length(background)
    + dict.size(groups)
    + int.max(list.length(external_jobs), external)
    - child
  let job_ids = dict.keys(groups) |> list.sort(string.compare) |> list.take(200)
  let unlisted =
    int.max(
      0,
      awaited_external - list.count(external_jobs, fn(job) { !job.service }),
    )
  ObservationSummary(
    live_job_count: count,
    job_ids:,
    running_jobs: job_summaries(
      background,
      in_background,
      groups,
      external_jobs,
    ),
    awaited_remote_jobs: unlisted,
  )
}

/// Backgrounded cells first, then local job groups and remote jobs by id.
fn job_summaries(
  background: List(BackgroundCellItem),
  in_background: fn(Option(String)) -> Bool,
  groups: Dict(String, Proc),
  external_jobs: List(RemoteJobItem),
) -> List(Job) {
  let cells =
    list.map(background, fn(cell) {
      Job(
        cell.id,
        None,
        scalars.take(cell.command, 4096),
        False,
        "cell",
        None,
        cell.started_at,
      )
    })
  let parent = fn(cell: Option(String)) {
    use <- bool.guard(when: !in_background(cell), return: None)
    cell
  }
  let local =
    dict.to_list(groups)
    |> list.map(fn(entry) {
      let #(id, group) = entry
      let pid = case group.pid {
        Some(pid) if pid > 0 -> Some(pid)
        _ -> None
      }
      Job(
        id,
        pid,
        scalars.take(group.command, 4096),
        group.service,
        "command",
        parent(group.cell),
        option.unwrap(group.started, 0),
      )
    })
  let remote =
    list.map(external_jobs, fn(job) {
      Job(
        job.id,
        None,
        scalars.take(job.command, 4096),
        job.service,
        "command",
        parent(job.cell),
        job.started,
      )
    })
  let jobs =
    list.append(local, remote)
    |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
  list.append(cells, jobs) |> list.take(100)
}

// ---- frame decoding ----

/// The identity fields a link record keeps.
@internal
pub fn identity_fields(target: Proc, epoch: Option(Int)) -> Dynamic {
  let fields =
    [
      #("pid", option.map(target.pid, dynamic.int)),
      #("pgid", option.map(target.pgid, dynamic.int)),
      #("leader", option.map(target.leader, dynamic.string)),
      #("epoch", option.map(epoch, dynamic.int)),
    ]
    |> list.filter_map(fn(field) {
      case field.1 {
        Some(value) -> Ok(#(dynamic.string(field.0), value))
        None -> Error(Nil)
      }
    })
  dynamic.properties(fields)
}

@internal
pub fn decode_track(
  received: kernel_frame.Frame,
  now_wall: Int,
) -> TrackAction {
  let frame = received.body
  case received.kind, received.id {
    kernel_frame.JobStart, Some(id) ->
      case decode.run(frame, decode.at(["pgid"], decode.int)) {
        Ok(pgid) if pgid > 1 ->
          AddGroup(
            id,
            supervision.Proc(
              ..supervision.group_of(frame),
              started: Some(now_wall),
            ),
          )
        _ -> NoTrack
      }
    kernel_frame.Job, Some(id) ->
      case field_dynamic(frame, "cleanup") {
        None -> NoTrack
        Some(cleanup) ->
          case decode.run(cleanup, decode.at(["gone"], decode.bool)) {
            Ok(True) -> RemoveGroup(id)
            _ -> LogJobCleanupFailed(id, cleanup)
          }
      }
    kernel_frame.Cleanup, _ ->
      case field_dynamic(frame, "failures") {
        Some(failures) -> LogKernelCleanupFailed(failures)
        None -> NoTrack
      }
    _, _ -> NoTrack
  }
}

@internal
pub fn decode_job_stop_answer(frame: Dynamic) -> JobStopAnswer {
  case
    decode.run(frame, decode.at(["ok"], decode.bool)),
    decode.run(frame, decode.at(["code"], decode.string))
  {
    Ok(True), _ -> JobStopped
    _, Ok("not_found") -> JobNotFoundAnswer
    _, _ ->
      case field_dynamic(frame, "error") {
        None -> JobStopFailed("could not stop remote job")
        Some(error) ->
          case decode.run(error, decode.string) {
            Ok(reason) -> JobStopFailed(reason)
            Error(_) -> JobStopFailed(native.term_text(error))
          }
      }
  }
}

@internal
pub fn decode_job_counts(frame: Dynamic) -> JobCountsUpdate {
  case decode.run(frame, decode.at(["live"], decode.int)) {
    Ok(live) if live >= 0 ->
      case field_dynamic(frame, "awaited") {
        None ->
          JobCounts(
            external: live,
            awaited: 0,
            items: parse_remote_jobs(field_dynamic(frame, "items")),
          )
        Some(value) ->
          case decode.run(value, decode.int) {
            Ok(awaited) if awaited >= 0 ->
              JobCounts(
                external: live,
                awaited:,
                items: parse_remote_jobs(field_dynamic(frame, "items")),
              )
            _ -> ExternalOnly(live)
          }
      }
    _ -> IgnoreJobCounts
  }
}

@internal
pub fn decode_cells_frame(frame: Dynamic) -> Option(CellsUpdate) {
  case decode.run(frame, decode.at(["live"], decode.int)) {
    Ok(live) if live >= 0 -> {
      let #(reset, background) = case live {
        0 -> #(True, [])
        _ -> #(
          False,
          parse_background_cells(field_dynamic(frame, "background_cells")),
        )
      }
      Some(CellsUpdate(
        live:,
        reset:,
        background:,
        quiescent: field_true(frame, "quiescent"),
        bloated: field_true(frame, "bloated"),
      ))
    }
    _ -> None
  }
}

@internal
pub fn classify_done(active_id: Option(String), id: String) -> DoneTarget {
  case active_id {
    Some(current) if current == id -> MatchActive
    _ if id != "snapshot" && id != "restore" -> DetachedDone
    _ -> OtherDone
  }
}

@internal
pub fn decode_started(data: String) -> Result(#(String, String, Bool), Nil) {
  let command = {
    use code <- decode.field("code", decode.string)
    use durable <- decode.optional_field("durable", False, durable_flag())
    decode.success(#(code, durable))
  }
  json.parse(data, command)
  |> result.map(fn(parsed) {
    let #(code, durable) = parsed
    #(first_line(code), cell_title.first_line(code), durable)
  })
  |> result.replace_error(Nil)
}

fn durable_flag() -> decode.Decoder(Bool) {
  decode.one_of(decode.bool, [decode.success(False)])
}

/// The cell's first line that is not blank or a comment
/// (`albedo_cells.first_line`).
fn first_line(code: String) -> String {
  case
    lines(code)
    |> list.map(string.trim)
    |> list.find(fn(line) { line != "" && !string.starts_with(line, "#") })
  {
    Ok(line) -> scalars.take(line, 200)
    Error(Nil) -> "python cell"
  }
}

/// A journaled cell's end is the `cells.finish` call the kernel makes here.
@internal
pub fn finished_call_id(frame: Dynamic) -> Option(String) {
  case
    field_string(frame, "method"),
    decode.run(frame, decode.at(["args", "id"], decode.string))
  {
    Some("cells.finish"), Ok(id) -> Some(id)
    _, _ -> None
  }
}

/// Whether a done frame asks for a new kernel.
@internal
pub fn restarts(frame: kernel_frame.Frame) -> Bool {
  case frame.kind {
    kernel_frame.Done(_) ->
      decode.run(frame.body, decode.at(["restart"], decode.bool)) == Ok(True)
    _ -> False
  }
}

@internal
pub fn configure_hooks_ok(answer: String) -> Bool {
  json.parse(answer, decode.at(["ok"], decode.bool)) == Ok(True)
}

@internal
pub fn signaled_job(
  groups: Dict(String, Proc),
  verdict: Dynamic,
) -> Result(#(String, Proc), Nil) {
  let shape = {
    use label <- decode.field("label", decode.string)
    use signals <- decode.field("signals", decode.list(decode.dynamic))
    decode.success(#(label, signals))
  }
  case decode.run(verdict, shape) {
    Ok(#("job " <> id, [_, ..])) ->
      dict.get(groups, id) |> result.map(fn(group) { #(id, group) })
    _ -> Error(Nil)
  }
}

// ---- host calls, journaling, and cell announcements ----

/// One host call's reply, with the fixed fallback when the host fails.
@internal
pub fn host_call(
  host: fn(String, Dynamic) -> String,
  method: String,
  args: Dynamic,
) -> String {
  case albedo_protect.attempt(fn() { host(method, args) }) {
    Ok(answer) -> answer
    Error(_) -> wire.failed_reply("unavailable", "runtime unavailable")
  }
}

@internal
pub fn record_late_claim(
  host: fn(String, Dynamic) -> String,
  ask: kernel_frame.AskKind,
  frame: Dynamic,
) -> Nil {
  case ask, recovery.late_claim(frame) {
    kernel_frame.CellClaim, Some(#(cell, done)) -> {
      process.spawn_unlinked(fn() {
        host_call(
          host,
          "cells.finish",
          dynamic.properties([
            #(dynamic.string("id"), dynamic.string(cell)),
            #(dynamic.string("outcome"), done),
          ]),
        )
      })
      Nil
    }
    _, _ -> Nil
  }
}

/// The newest 100 job and trace frames, what `events` hands out.
@internal
pub fn journal_frame(events: List(String), frame: Dynamic) -> List(String) {
  list.take([encode_dynamic(frame), ..events], 100)
}

@internal
pub fn journal_detached_done(
  host: fn(String, Dynamic) -> String,
  id: String,
  status: Option(CellStatus),
  frame: Dynamic,
  synthesized_summary: Option(String),
  sleep: fn(Int) -> Nil,
) -> Nil {
  let wake = case synthesized_summary, status {
    Some(summary), Some(status) if status != cell_status.Backgrounded -> [
      EndedCell(
        id,
        status,
        decode.run(frame, decode.at(["duration"], number()))
          |> result.unwrap(0.0),
        summary,
        "",
      ),
    ]
    _, _ -> []
  }
  process.spawn_unlinked(fn() {
    let _finished =
      host_call(
        host,
        "cells.finish",
        dynamic.properties([
          #(dynamic.string("id"), dynamic.string(id)),
          #(dynamic.string("outcome"), frame),
        ]),
      )
    announce(host, wake, sleep)
  })
  Nil
}

/// The wake `albedo_cells.announce_cells` sends, for cells ended here. A
/// busy session is asked again every two seconds, as the kernel asks.
@internal
pub fn announce(
  host: fn(String, Dynamic) -> String,
  cells: List(EndedCell),
  sleep: fn(Int) -> Nil,
) -> Nil {
  use <- bool.guard(when: cells == [], return: Nil)
  announce_tries(host, cells, 150, sleep)
}

fn announce_tries(
  host: fn(String, Dynamic) -> String,
  cells: List(EndedCell),
  tries: Int,
  sleep: fn(Int) -> Nil,
) -> Nil {
  use <- bool.guard(tries <= 0, Nil)
  let display =
    list.map(cells, fn(cell) {
      "cell finished (status="
      <> cell_status.wire_name(cell.status)
      <> ", ran "
      <> one_decimal(cell.ran)
      <> "s): "
      <> cell.summary
    })
    |> string.join("\n")
  let listed_cells =
    list.map(cells, fn(cell) {
      cell.id
      <> ": status="
      <> cell_status.wire_name(cell.status)
      <> ", ran "
      <> one_decimal(cell.ran)
      <> "s"
      <> case cell.why {
        "" -> ""
        why -> " " <> why
      }
    })
    |> string.join("; ")
  let args =
    dynamic.properties([
      #(dynamic.string("display"), dynamic.string(display)),
      #(
        dynamic.string("text"),
        dynamic.string(
          "<system-note>background python cells finished: "
          <> listed_cells
          <> ". output.read(id) reads the output and await cells.info(id) reads the status; "
          <> "continue for as many cells as you need, and when you are finished, reply or call await end_turn() to go idle without user-facing output.</system-note>",
        ),
      ),
    ])
  let busy = {
    use ok <- decode.field("ok", decode.bool)
    use code <- decode.field("code", decode.string)
    decode.success(!ok && code == "busy")
  }
  case json.parse(host_call(host, "cells.completed", args), busy) {
    Ok(True) -> {
      sleep(2000)
      announce_tries(host, cells, tries - 1, sleep)
    }
    _ -> Nil
  }
}

@internal
pub fn done_map(
  id: String,
  status: CellStatus,
  ran: Float,
  note: String,
) -> Dynamic {
  dynamic.properties([
    #(dynamic.string("type"), dynamic.string("done")),
    #(dynamic.string("id"), dynamic.string(id)),
    #(dynamic.string("status"), dynamic.string(cell_status.wire_name(status))),
    #(dynamic.string("duration"), dynamic.float(ran)),
    #(dynamic.string("output"), dynamic.string(note)),
    #(dynamic.string("value"), dynamic.string("")),
    #(dynamic.string("truncated"), dynamic.bool(False)),
    #(dynamic.string("images"), dynamic.list([])),
  ])
}

/// The done frame the driver answers for a cell the kernel could not.
@internal
pub fn done_json(
  id: String,
  status: CellStatus,
  ran: Float,
  note: String,
) -> String {
  encode_dynamic(done_map(id, status, ran, note))
}

@internal
pub fn seconds(milliseconds: Int) -> Float {
  int.to_float(milliseconds) /. 1000.0
}

// ---- primitive decoding helpers ----

@internal
pub fn field_dynamic(value: Dynamic, name: String) -> Option(Dynamic) {
  decode.run(value, decode.at([name], decode.dynamic)) |> option.from_result
}

@internal
pub fn field_string(value: Dynamic, name: String) -> Option(String) {
  decode.run(value, decode.at([name], decode.string)) |> option.from_result
}

@internal
pub fn field_true(value: Dynamic, name: String) -> Bool {
  decode.run(value, decode.at([name], decode.bool)) == Ok(True)
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [decode.map(decode.int, int.to_float)])
}

@internal
pub fn parse_background_cells(
  items: Option(Dynamic),
) -> List(BackgroundCellItem) {
  let cell = {
    use id <- decode.field("id", decode.string)
    use command <- decode.field("command", decode.string)
    use started_at <- decode.optional_field("started_at", 0, start_time())
    decode.success(BackgroundCellItem(id, command, started_at))
  }
  listed(items, cell)
}

/// The remote jobs a "jobs" frame or a hello lists.
@internal
pub fn parse_remote_jobs(items: Option(Dynamic)) -> List(RemoteJobItem) {
  let job = {
    use id <- decode.field("id", decode.string)
    use command <- decode.field("command", decode.string)
    use service <- decode.optional_field(
      "service",
      False,
      decode.one_of(decode.bool, [decode.success(False)]),
    )
    use cell <- decode.optional_field(
      "cell",
      None,
      decode.one_of(decode.map(decode.string, Some), [decode.success(None)]),
    )
    use started <- decode.optional_field("started", 0, start_time())
    decode.success(RemoteJobItem(id, command, service, cell, started))
  }
  listed(items, job)
}

/// The items of a list that decode, the others dropped.
fn listed(items: Option(Dynamic), item: decode.Decoder(a)) -> List(a) {
  case items {
    None -> []
    Some(items) ->
      decode.run(items, decode.list(decode.dynamic))
      |> result.unwrap([])
      |> list.filter_map(fn(value) {
        decode.run(value, item) |> result.replace_error(Nil)
      })
  }
}

fn start_time() -> decode.Decoder(Int) {
  decode.one_of(
    decode.int
      |> decode.then(fn(value) {
        use <- bool.guard(when: value >= 0, return: decode.success(value))
        decode.success(0)
      }),
    [decode.success(0)],
  )
}

@internal
pub fn none_atom() -> Dynamic {
  atom.to_dynamic(atom.create("none"))
}

fn one_decimal(value: Float) -> String {
  text.to_string(
    io_lib_format(charlist.from_string("~.1f"), [to_dynamic(value)]),
  )
  |> result.lazy_unwrap(fn() { float.to_string(value) })
}

/// A decoded frame back to JSON text.
@internal
pub fn encode_dynamic(value: Dynamic) -> String {
  albedo_json.encode(value)
}

@internal
pub fn to_dynamic(value: a) -> Dynamic {
  term.to_dynamic(value)
}

@external(erlang, "erlang", "is_map")
@internal
pub fn is_map(value: Dynamic) -> Bool

@external(erlang, "maps", "without")
@internal
pub fn maps_without(keys: List(Dynamic), map: Dynamic) -> Dynamic

@external(erlang, "maps", "put")
@internal
pub fn maps_put(key: Dynamic, value: Dynamic, map: Dynamic) -> Dynamic

@external(erlang, "io_lib", "format")
fn io_lib_format(format: Charlist, args: List(Dynamic)) -> Dynamic

@external(erlang, "binary", "split")
fn binary_split(data: BitArray, pattern: BitArray) -> List(BitArray)
