//// The export HTTP service below `/extensions/export/`: the model's state
//// and removal, and each session's exports with their review and download.
//// Every handler runs on the request's own process; slow work runs on the
//// coordinator's processes, never here.

import albedo_clock
import albedo_ext_export/coordinator
import albedo_ext_export/files
import albedo_ext_export/job
import albedo_ext_export/ledger
import albedo_ext_export/model
import albedo_file
import albedo_file/stream
import albedo_local_models as local_models
import albedo_process/actor_call
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/http_api as api
import albedo_sdk/trace_source
import albedo_wire/export as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub fn admission(
  _path: List(String),
  _method: http.Method,
) -> extension.Admission {
  extension.Admission(extension.DaemonToken, 4096)
}

pub fn handle(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  case dispatch(coordinator, daemon, path, req) {
    Ok(response) -> response
    Error(failure) -> api.fail(failure)
  }
}

fn dispatch(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let missing = no_route()
  use route <- result.try(
    api.route("export", req.method, path) |> result.replace_error(missing),
  )
  // Deletes and cancellation have always ignored queries.
  use fields <- result.try(case route {
    router.DeleteExportModel
    | router.DeleteExport(_)
    | router.CancelExport(_) -> Ok([])
    _ -> api.route_query(req, route)
  })
  case route {
    router.CreateExport(session) -> create(coordinator, daemon, session, req)
    router.ListExports(session) ->
      list_jobs(coordinator, daemon, session, fields)
    router.GetExportModel -> Ok(api.reply(200, model_state(daemon.home)))
    router.DeleteExportModel -> delete_model(coordinator, daemon, req)
    _ -> export_resource(coordinator, daemon, req, route, fields)
  }
}

fn export_resource(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  route: router.Route,
  fields: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  case route {
    router.GetExport(id) -> {
      use found <- result.try(load(daemon, id))
      job_response(200, coordinator, found)
    }
    router.DeleteExport(id) -> remove(coordinator, daemon, id)
    router.PreviewExport(id) -> preview(daemon, id, fields)
    router.ListExportFindings(id) -> findings(daemon, id, fields)
    router.DownloadExport(id) -> archive(daemon, id, req)
    router.ApproveExport(id) -> approve(coordinator, daemon, id, req)
    router.CancelExport(id) -> cancel(coordinator, daemon, id, req)
    _ -> Error(no_route())
  }
}

fn delete_model(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(api.empty_body(req))
  use answer <- result.try(ask(coordinator, coordinator.RemoveModel))
  case answer {
    Ok(Nil) -> Ok(api.reply(200, model_state(daemon.home)))
    Error(coordinator.InUse) ->
      Error(api.Failure(409, "model_in_use", "an export is using the model"))
    Error(coordinator.Undeletable) ->
      Error(api.Failure(
        503,
        "model_unwritable",
        "the model folder could not be changed",
      ))
  }
}

fn no_route() -> api.Failure {
  api.Failure(404, "not_found", "no such export route")
}

/// Calls the coordinator, waiting at most fifteen seconds.
fn ask(
  coordinator: Subject(coordinator.Message),
  make: fn(Subject(a)) -> coordinator.Message,
) -> Result(a, api.Failure) {
  actor_call.try_call(coordinator, 15_000, make)
  |> result.replace_error(api.Failure(
    503,
    "export_unavailable",
    "the export service did not answer",
  ))
}

fn storage_failed() -> api.Failure {
  api.Failure(503, "storage_failed", "the export ledger could not be read")
}

fn not_found() -> api.Failure {
  api.Failure(404, "not_found", "no such export")
}

// ---- model -------------------------------------------------------------------

/// What this machine has of the model.
fn model_state(home: String) -> json.Json {
  let pinned = model.pinned()
  let look = local_models.look(model.store(home), pinned)
  let total = model.total_bytes(pinned)
  let state = case look.missing {
    0 -> wire.ExportModelStateReady
    missing if missing < total -> wire.ExportModelStatePartial
    _ -> wire.ExportModelStateAbsent
  }
  let owned =
    list.any(look.found, fn(found) { found.owner == local_models.Albedo })
  let owner = case owned, look.missing {
    True, _ -> Some(wire.ExportModelOwnerAlbedo)
    False, 0 -> Some(wire.ExportModelOwnerHuggingFace)
    False, _ -> None
  }
  wire.encode_export_model(wire.ExportModel(
    state:,
    owner:,
    repository: pinned.repository,
    revision: pinned.revision,
    bytes_total: total,
    bytes_missing: look.missing,
    runnable: result.is_ok(model.runner()),
  ))
}

// ---- jobs --------------------------------------------------------------------

/// A job as clients see it, with the running job's live progress. A stored
/// category or omission this build does not know is a storage failure: the
/// counts must never quietly leave something out.
fn job_record(
  coordinator: Subject(coordinator.Message),
  record: ledger.Job,
) -> Result(wire.ExportJob, api.Failure) {
  let #(phase, progress) = job_progress(coordinator, record)
  use categories <- result.try(
    list.try_map(record.categories, fn(pair) {
      wire.export_category_from_string(pair.0)
      |> result.map(wire.ExportCategoryCount(_, pair.1))
    })
    |> result.replace_error(storage_failed()),
  )
  use omissions <- result.map(
    list.try_map(record.omissions, fn(pair) {
      wire.export_omission_kind_from_string(pair.0)
      |> result.map(wire.ExportOmissionCount(_, pair.1))
    })
    |> result.replace_error(storage_failed()),
  )
  wire.ExportJob(
    id: record.id,
    session_id: record.bounds.session,
    scope: case record.bounds.scope {
      trace_source.WholeSession -> wire.ExportJobScopeSession
      trace_source.LatestTurn -> wire.ExportJobScopeTurn
    },
    state: job_state(record.state),
    phase:,
    created_at: albedo_clock.format_rfc3339(record.created_at),
    updated_at: albedo_clock.format_rfc3339(record.updated_at),
    first: record.bounds.first,
    upper: record.bounds.upper,
    request_upper: record.bounds.request_upper,
    progress:,
    findings: record.findings,
    lines: record.lines,
    categories:,
    omissions:,
    archive: option.map(record.archive, fn(archive) {
      wire.ExportJobArchive(bytes: archive.0, sha256: archive.1)
    }),
    error: option.map(record.failure, job_error),
    revision: record.revision,
  )
}

fn job_progress(
  coordinator: Subject(coordinator.Message),
  record: ledger.Job,
) -> #(Option(wire.ExportJobPhase), wire.ExportJobProgress) {
  let live = case record.state {
    ledger.Running ->
      ask(coordinator, coordinator.Live(record.id, _))
      |> result.unwrap(None)
    _ -> None
  }
  case live, record.state {
    Some(progress), _ -> #(
      Some(case progress.phase {
        job.Checking -> wire.ExportJobPhaseChecking
        job.Downloading -> wire.ExportJobPhaseDownloading
        job.Collecting -> wire.ExportJobPhaseCollecting
        job.Scanning -> wire.ExportJobPhaseScanning
        job.Packaging -> wire.ExportJobPhasePackaging
      }),
      wire.ExportJobProgress(progress.done, progress.total),
    )
    None, ledger.Running -> #(
      Some(wire.ExportJobPhaseChecking),
      wire.ExportJobProgress(0, 0),
    )
    None, _ -> #(
      None,
      wire.ExportJobProgress(record.progress.0, record.progress.1),
    )
  }
}

fn job_state(state: ledger.State) -> wire.ExportJobState {
  case state {
    ledger.Running -> wire.ExportJobStateRunning
    ledger.Review -> wire.ExportJobStateReview
    ledger.Ready -> wire.ExportJobStateReady
    ledger.Failed -> wire.ExportJobStateFailed
    ledger.Cancelled -> wire.ExportJobStateCancelled
  }
}

fn job_error(failure: ledger.Failure) -> wire.ExportJobError {
  let #(needed, free) = case failure {
    ledger.DiskFull(needed:, free:) -> #(Some(needed), Some(free))
    _ -> #(None, None)
  }
  wire.ExportJobError(
    code: case failure {
      ledger.DownloadStopped -> wire.ExportJobErrorCodeDownloadStopped
      ledger.DownloadRefused -> wire.ExportJobErrorCodeDownloadRefused
      ledger.DownloadDamaged -> wire.ExportJobErrorCodeDownloadDamaged
      ledger.DiskFull(..) -> wire.ExportJobErrorCodeDiskFull
      ledger.ModelUnwritable -> wire.ExportJobErrorCodeModelUnwritable
      ledger.RouteUnusable -> wire.ExportJobErrorCodeRouteUnusable
      ledger.RunnerMissing -> wire.ExportJobErrorCodeRunnerMissing
      ledger.ModelUnusable -> wire.ExportJobErrorCodeModelUnusable
      ledger.WorkerFailed -> wire.ExportJobErrorCodeWorkerFailed
      ledger.WorkerTimeout -> wire.ExportJobErrorCodeWorkerTimeout
      ledger.WorkerInvalidReply -> wire.ExportJobErrorCodeWorkerInvalidReply
      ledger.TooLarge -> wire.ExportJobErrorCodeTooLarge
      ledger.KnownSecretSurvived -> wire.ExportJobErrorCodeKnownSecretSurvived
      ledger.KeyCollision -> wire.ExportJobErrorCodeKeyCollision
      ledger.SourceUnreadable -> wire.ExportJobErrorCodeSourceUnreadable
      ledger.CredentialsUnreadable ->
        wire.ExportJobErrorCodeCredentialsUnreadable
      ledger.StorageFailed -> wire.ExportJobErrorCodeStorageFailed
      ledger.Interrupted -> wire.ExportJobErrorCodeInterrupted
      ledger.TraceTooLarge -> wire.ExportJobErrorCodeTraceTooLarge
      ledger.Internal -> wire.ExportJobErrorCodeInternal
    },
    detail: ledger.failure_detail(failure),
    bytes_needed: needed,
    bytes_free: free,
  )
}

fn etag(record: ledger.Job) -> String {
  "\"export-" <> record.id <> "-" <> int.to_string(record.revision) <> "\""
}

fn job_response(
  status: Int,
  coordinator: Subject(coordinator.Message),
  record: ledger.Job,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use shown <- result.map(job_record(coordinator, record))
  api.reply(status, wire.encode_export_job(shown))
  |> response.set_header("etag", etag(record))
}

/// The lowercase UUID shape every export id has; it names a directory.
fn uuid(id: String) -> Bool {
  case <<id:utf8>> {
    <<
      a:bytes-size(8),
      "-":utf8,
      b:bytes-size(4),
      "-":utf8,
      c:bytes-size(4),
      "-":utf8,
      d:bytes-size(4),
      "-":utf8,
      e:bytes-size(12),
    >> -> list.all([a, b, c, d, e], lower_hex)
    _ -> False
  }
}

fn lower_hex(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>>
      if byte >= 0x30 && byte <= 0x39 || byte >= 0x61 && byte <= 0x66
    -> lower_hex(rest)
    _ -> False
  }
}

fn load(
  daemon: extension.Daemon,
  id: String,
) -> Result(ledger.Job, api.Failure) {
  use <- bool.guard(!uuid(id), Error(not_found()))
  case ledger.get(daemon.storage, id) {
    Error(_) -> Error(storage_failed())
    Ok(None) -> Error(not_found())
    Ok(Some(record)) -> Ok(record)
  }
}

fn create(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  session: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use wire.ExportCreate(id:, scope:) <- result.try(api.schema_body(
    req,
    wire.export_create_decoder(),
  ))
  let scope = case scope {
    wire.ExportCreateScopeSession -> trace_source.WholeSession
    wire.ExportCreateScopeTurn -> trace_source.LatestTurn
  }
  let now = albedo_clock.system_ms()
  use <- bool.guard(
    !uuid(id) || api.validate_id(id, now) != Ok(Nil),
    Error(api.invalid(
      "id must be a lowercase UUIDv7 created within the last week",
    )),
  )
  use found <- result.try(
    history.find(daemon.storage, session)
    |> result.replace_error(storage_failed()),
  )
  use <- bool.guard(
    found == None,
    Error(api.Failure(404, "session_not_found", "no such session")),
  )
  use bounds <- result.try(
    trace_source.capture(daemon.storage, session, scope)
    |> result.replace_error(storage_failed()),
  )
  use answer <- result.try(ask(coordinator, coordinator.Admit(id, bounds, _)))
  case answer {
    Ok(ledger.Inserted(record)) -> job_response(202, coordinator, record)
    Ok(ledger.Existing(record)) -> job_response(200, coordinator, record)
    Ok(ledger.Conflict) ->
      Error(api.Failure(
        409,
        "export_conflict",
        "an export with this id exists for another session or scope",
      ))
    Error(coordinator.Busy) ->
      Error(api.Failure(
        409,
        "export_busy",
        "another export is running on this daemon; try again when it finishes or cancel it",
      ))
    Error(coordinator.NoRunner) ->
      Error(api.Failure(
        409,
        ledger.failure_code(ledger.RunnerMissing),
        ledger.failure_detail(ledger.RunnerMissing),
      ))
    Error(coordinator.Unrecorded) -> Error(storage_failed())
  }
}

fn list_jobs(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  session: String,
  fields: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  // This list historically clamps zero to one, as preview and findings do.
  // The shared Limit schema starts at one, so normalize before decoding.
  let fields =
    list.map(fields, fn(field) {
      case field {
        #("limit", "0") -> #("limit", "1")
        _ -> field
      }
    })
  use query <- result.try(api.decode_query_fields(
    fields,
    params.decode_list_exports_query,
  ))
  use offset <- result.try(case query.next {
    None -> Ok(0)
    Some(token) ->
      case int.parse(token) {
        Ok(offset) if offset > 0 -> Ok(offset)
        _ -> Error(api.invalid("next is not a token for this list"))
      }
  })
  use #(jobs, more) <- result.try(
    ledger.list(daemon.storage, session, offset, query.limit)
    |> result.replace_error(storage_failed()),
  )
  use items <- result.map(list.try_map(jobs, job_record(coordinator, _)))
  let next = case more {
    True -> Some(int.to_string(offset + query.limit))
    False -> None
  }
  api.reply(200, wire.encode_export_job_page(wire.ExportJobPage(items:, next:)))
}

fn reviewable(record: ledger.Job) -> Result(Nil, api.Failure) {
  case record.state {
    ledger.Review | ledger.Ready -> Ok(Nil)
    _ ->
      Error(api.Failure(
        409,
        "export_not_reviewable",
        "the export has no redacted copy to review",
      ))
  }
}

/// Bytes of one row a preview item carries at most.
const piece_bytes = 262_144

/// Bytes of rows a preview page carries at most, before JSON escaping.
const page_bytes = 786_432

fn preview(
  daemon: extension.Daemon,
  id: String,
  fields: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query_fields(
    fields,
    params.decode_preview_export_query,
  ))
  let limit = int.max(1, query.limit)
  use record <- result.try(load(daemon, id))
  use _ <- result.try(reviewable(record))
  use #(line, offset) <- result.try(case query.next {
    None -> Ok(#(1, 0))
    Some(token) -> cursor(token)
  })
  let trace = files.path(daemon.home, id, files.trace_name)
  use #(items, next) <- result.try(
    pieces(daemon.home, id, trace, record.lines, line, offset, limit, 0, []),
  )
  Ok(api.reply(
    200,
    wire.encode_export_preview_page(wire.ExportPreviewPage(
      items: list.reverse(items),
      next:,
    )),
  ))
}

fn cursor(token: String) -> Result(#(Int, Int), api.Failure) {
  let refused = api.invalid("next is not a token for this list")
  case string.split(token, ".") {
    [line, offset] ->
      case int.parse(line), int.parse(offset) {
        Ok(line), Ok(offset) if line >= 1 && offset >= 0 -> Ok(#(line, offset))
        _, _ -> Error(refused)
      }
    _ -> Error(refused)
  }
}

fn pieces(
  home: String,
  id: String,
  trace: String,
  lines: Int,
  line: Int,
  offset: Int,
  limit: Int,
  used: Int,
  acc: List(wire.ExportPreviewLine),
) -> Result(#(List(wire.ExportPreviewLine), Option(String)), api.Failure) {
  let token = Some(int.to_string(line) <> "." <> int.to_string(offset))
  case line > lines {
    True -> Ok(#(acc, None))
    False ->
      case list.length(acc) >= limit || used >= page_bytes {
        True -> Ok(#(acc, token))
        False -> {
          use #(start, end) <- result.try(
            files.line_offsets(home, id, line)
            |> result.replace_error(storage_failed()),
          )
          // The row without its newline.
          let length = end - start - 1
          use <- bool.guard(
            offset > length,
            Error(api.invalid("next is past the row")),
          )
          let wanted = int.min(piece_bytes, length - offset)
          use bytes <- result.try(
            albedo_file.read_range(trace, start + offset, wanted)
            |> result.replace_error(storage_failed()),
          )
          let complete = offset + bit_array.byte_size(bytes) >= length
          let bytes = case complete {
            True -> bytes
            False -> whole_scalars(bytes)
          }
          use text <- result.try(
            bit_array.to_string(bytes) |> result.replace_error(storage_failed()),
          )
          let item = wire.ExportPreviewLine(line:, offset:, text:, complete:)
          let size = bit_array.byte_size(bytes)
          let #(line, offset) = case complete {
            True -> #(line + 1, 0)
            False -> #(line, offset + size)
          }
          pieces(home, id, trace, lines, line, offset, limit, used + size, [
            item,
            ..acc
          ])
        }
      }
  }
}

/// `bytes` without an unfinished UTF-8 sequence at its end.
fn whole_scalars(bytes: BitArray) -> BitArray {
  let size = bit_array.byte_size(bytes)
  let lead = lead_back(bytes, size - 1, 0)
  case lead {
    Ok(#(at, needed)) if at + needed > size ->
      bit_array.slice(bytes, 0, at) |> result.unwrap(bytes)
    _ -> bytes
  }
}

/// The position and length of the last scalar's leading byte, looking at
/// most four bytes back.
fn lead_back(bytes: BitArray, at: Int, seen: Int) -> Result(#(Int, Int), Nil) {
  use <- bool.guard(at < 0 || seen >= 4, Error(Nil))
  use byte <- result.try(bit_array.slice(bytes, at, 1))
  case byte {
    <<0b0:1, _:7>> -> Ok(#(at, 1))
    <<0b110:3, _:5>> -> Ok(#(at, 2))
    <<0b1110:4, _:4>> -> Ok(#(at, 3))
    <<0b11110:5, _:3>> -> Ok(#(at, 4))
    _ -> lead_back(bytes, at - 1, seen + 1)
  }
}

fn findings(
  daemon: extension.Daemon,
  id: String,
  fields: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query_fields(
    fields,
    params.decode_list_export_findings_query,
  ))
  let limit = int.max(1, query.limit)
  use <- bool.guard(
    query.line_from > 9_007_199_254_740_991,
    Error(api.invalid("query integer is outside its allowed range")),
  )
  use after <- result.try(case query.next {
    None -> Ok(#(0, -1))
    Some(token) -> cursor(token)
  })
  use record <- result.try(load(daemon, id))
  use _ <- result.try(reviewable(record))
  use #(page, more) <- result.try(
    ledger.findings(daemon.storage, id, query.line_from, after, limit)
    |> result.replace_error(storage_failed()),
  )
  let next = case more, list.last(page) {
    True, Ok(last) ->
      Some(int.to_string(last.line) <> "." <> int.to_string(last.ord))
    _, _ -> None
  }
  use items <- result.map(
    list.try_map(page, finding)
    |> result.replace_error(storage_failed()),
  )
  api.reply(
    200,
    wire.encode_export_finding_page(wire.ExportFindingPage(items:, next:)),
  )
}

fn finding(found: ledger.Finding) -> Result(wire.ExportFinding, Nil) {
  use target <- result.try(
    wire.export_finding_target_from_string(ledger.target_name(found)),
  )
  use category <- result.try(wire.export_category_from_string(found.category))
  use source <- result.map(wire.export_finding_source_from_string(found.source))
  wire.ExportFinding(
    line: found.line,
    path: found.path,
    target:,
    category:,
    source:,
    start: found.start,
    end: found.end,
  )
}

fn approve(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use wire.ExportApprove(reviewed:) <- result.try(api.schema_body(
    req,
    wire.export_approve_decoder(),
  ))
  use <- bool.guard(!reviewed, Error(api.invalid("reviewed must be true")))
  use record <- result.try(load(daemon, id))
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_approve_export_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(record)))
  use approval <- result.try(
    ledger.approve(daemon.storage, id, record.revision)
    |> result.replace_error(storage_failed()),
  )
  case approval {
    ledger.Approved(record) -> job_response(200, coordinator, record)
    ledger.Missing -> Error(not_found())
    ledger.StaleRevision ->
      Error(api.Failure(
        412,
        "precondition_failed",
        "the observed resource has changed",
      ))
    ledger.NotReviewable ->
      Error(api.Failure(
        409,
        "export_not_reviewable",
        "only an export in review can be approved",
      ))
  }
}

fn archive(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use record <- result.try(load(daemon, id))
  use #(size, sha256) <- result.try(case record.state, record.archive {
    ledger.Ready, Some(archive) -> Ok(archive)
    _, _ ->
      Error(api.Failure(
        409,
        "export_not_ready",
        "only an approved export can be downloaded",
      ))
  })
  let path = files.path(daemon.home, id, files.archive_name)
  use <- bool.guard(stream.size(path) != Ok(size), Error(storage_failed()))
  let tag = "\"sha256-" <> sha256 <> "\""
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_download_export_headers,
  ))
  let ranged = case headers.if_range {
    Some(value) if value != tag -> None
    _ -> headers.range
  }
  use #(status, from, length) <- result.try(case ranged {
    None -> Ok(#(200, 0, size))
    Some(header) -> byte_range(header, size)
  })
  use body <- result.try(
    mist.send_file(path, offset: from, limit: Some(length))
    |> result.replace_error(storage_failed()),
  )
  let response =
    response.new(status)
    |> response.set_header("content-type", "application/zip")
    |> response.set_header(
      "content-disposition",
      "attachment; filename=\"albedo-trace-" <> id <> ".zip\"",
    )
    |> response.set_header("etag", tag)
    |> response.set_header("accept-ranges", "bytes")
    |> response.set_header("cache-control", "no-store")
    |> response.set_header("content-length", int.to_string(length))
    |> response.set_body(body)
  Ok(case status {
    206 ->
      response.set_header(
        response,
        "content-range",
        "bytes "
          <> int.to_string(from)
          <> "-"
          <> int.to_string(from + length - 1)
          <> "/"
          <> int.to_string(size),
      )
    _ -> response
  })
}

/// One `bytes=N-` or `bytes=N-M` range of a `size`-byte body.
fn byte_range(
  header: String,
  size: Int,
) -> Result(#(Int, Int, Int), api.Failure) {
  let span = {
    use #(before, spec) <- result.try(string.split_once(header, "bytes="))
    use #(from, to) <- result.try(string.split_once(spec, "-"))
    use from <- result.try(int.parse(from))
    use to <- result.try(case to {
      "" -> Ok(size - 1)
      _ -> int.parse(to)
    })
    let valid = before == "" && from >= 0 && from < size && from <= to
    use <- bool.guard(!valid, Error(Nil))
    Ok(#(206, from, int.min(to, size - 1) - from + 1))
  }
  result.replace_error(
    span,
    api.Failure(
      416,
      "range_not_satisfiable",
      "the range is outside the archive",
    ),
  )
}

fn cancel(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(api.empty_body(req))
  use record <- result.try(load(daemon, id))
  use _ <- result.try(stop(coordinator, daemon, record))
  use record <- result.try(load(daemon, id))
  job_response(200, coordinator, record)
}

/// Cancels `record`: a running export stops its worker, and a finished one
/// loses its files. Failed and cancelled exports stay as they are.
fn stop(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  record: ledger.Job,
) -> Result(Nil, api.Failure) {
  case record.state {
    ledger.Failed | ledger.Cancelled -> Ok(Nil)
    _ -> {
      use _ <- result.try(
        ledger.cancel(daemon.storage, record.id)
        |> result.replace_error(storage_failed()),
      )
      use _ <- result.try(ask(coordinator, coordinator.CancelJob(record.id, _)))
      let _deleted =
        albedo_file.delete_tree(files.directory(daemon.home, record.id))
      ledger.drop_findings(daemon.storage, record.id)
      |> result.replace_error(storage_failed())
    }
  }
}

fn remove(
  coordinator: Subject(coordinator.Message),
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use record <- result.try(load(daemon, id))
  use _ <- result.try(stop(coordinator, daemon, record))
  use _ <- result.try(
    ledger.delete(daemon.storage, id) |> result.replace_error(storage_failed()),
  )
  let _deleted = albedo_file.delete_tree(files.directory(daemon.home, id))
  Ok(response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new())))
}
