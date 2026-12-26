//// One export, run on its own process: the model is found or downloaded;
//// the selected history is read once, inside one read snapshot, into a
//// private staging file; the staged rows are redacted through the worker in
//// bounded batches and written as the redacted trace; then the report, the
//// manifest and the archive are written and the job is published for review. The staging file is gone
//// before anything is published, and every file is private to the user.
//// A cancel arrives on `cancel` and is honoured between steps and while
//// the worker works.

import albedo_bytes/scalars
import albedo_ext_export/archive
import albedo_ext_export/events
import albedo_ext_export/files
import albedo_ext_export/ledger
import albedo_ext_export/model
import albedo_ext_export/secrets
import albedo_ext_export/stop.{type Stop, Cancelled, Failed}
import albedo_ext_export/trace_value
import albedo_ext_export/worker
import albedo_file
import albedo_file/stream
import albedo_local_models as local_models
import albedo_sdk/storage
import albedo_sdk/trace_source
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string

pub type Phase {
  /// Reading model files to check them.
  Checking
  Downloading
  Collecting
  Scanning
  Packaging
}

/// How far a job is in its phase: bytes while it downloads the model, and
/// the Unicode scalars of free text finished while it scans.
pub type Progress {
  Progress(phase: Phase, done: Int, total: Int)
}

pub type Context {
  Context(
    storage: storage.Storage,
    job: ledger.Job,
    models: local_models.Store,
    home: String,
    cancel: Subject(Nil),
    report: fn(Progress) -> Nil,
  )
}

pub type Outcome {
  Published
  Stopped(Stop)
}

const staging_name = "staging.frames"

/// Payload bytes read per page of history.
const page_budget = 4_194_304

/// Items and UTF-8 bytes per worker batch; one item larger than the byte
/// bound goes alone.
const batch_items = 64

const batch_bytes = 4_194_304

/// Runs the export and answers how it ended. The caller records a stop.
pub fn run(context: Context) -> Outcome {
  let directory = files.directory(context.home, context.job.id)
  let outcome = {
    use model <- result.try(install(context))
    use _ <- result.try(open_directory(directory))
    use collected <- result.try(collect(context, directory))
    use scanned <- result.try(scan(context, model, directory, collected))
    albedo_file.delete(albedo_file.join(directory, staging_name))
    use _ <- result.try(cancelled(context))
    context.report(Progress(Packaging, 0, 0))
    use published <- result.try(archive.write(
      context.storage,
      context.job,
      context.home,
      scanned,
    ))
    case ledger.publish(context.storage, context.job.id, published) {
      Ok(True) -> Ok(Nil)
      Ok(False) -> Error(Cancelled)
      Error(_) -> Error(Failed(ledger.StorageFailed))
    }
  }
  case outcome {
    Ok(Nil) -> Published
    Error(stop) -> {
      let _deleted = albedo_file.delete_tree(directory)
      Stopped(stop)
    }
  }
}

fn install(context: Context) -> Result(model.Files, Stop) {
  use progress <- model.install(context.models, context.cancel)
  context.report(case progress {
    local_models.Checking -> Progress(Checking, 0, 0)
    local_models.Downloading(done:, total:) ->
      Progress(Downloading, done, total)
  })
}

fn open_directory(directory: String) -> Result(Nil, Stop) {
  {
    use _ <- result.try(albedo_file.ensure_directory(directory))
    albedo_file.change_mode(directory, 0o700)
  }
  |> result.replace_error(Failed(ledger.StorageFailed))
}

fn cancelled(context: Context) -> Result(Nil, Stop) {
  case process.receive(context.cancel, 0) {
    Ok(Nil) -> Error(Cancelled)
    Error(Nil) -> Ok(Nil)
  }
}

/// What collecting found: staged rows, the free text they hold, and what
/// the trace leaves out.
type Collected {
  Collected(rows: Int, total: Int, omissions: Dict(String, Int))
}

fn collect(context: Context, directory: String) -> Result(Collected, Stop) {
  context.report(Progress(Collecting, 0, 0))
  let staging = albedo_file.join(directory, staging_name)
  use writer <- result.try(
    stream.create(staging)
    |> result.replace_error(Failed(ledger.StorageFailed)),
  )
  let stage = fn(state: Collected, event: events.Event) {
    use _ <- result.try(cancelled(context))
    let event = events.bound(event)
    let body = json.to_string(trace_value.to_staging(event.value))
    let frame = <<string.code_unit_size(body):32, body:utf8>>
    use _ <- result.try(
      stream.write(writer, frame)
      |> result.replace_error(Failed(ledger.StorageFailed)),
    )
    Ok(Collected(
      rows: state.rows + 1,
      total: state.total + trace_value.text_scalars(event.value),
      omissions: list.fold(event.omissions, state.omissions, fn(counts, kind) {
        dict.upsert(counts, events.omission_name(kind), fn(count) {
          option.unwrap(count, 0) + 1
        })
      }),
    ))
  }
  let walked =
    trace_source.collect(
      context.storage,
      context.job.bounds,
      page_budget,
      Collected(0, 0, dict.new()),
      fn(state, row) { list.try_fold(events.row_events(row), state, stage) },
      fn(state, request) { stage(state, events.request_event(request)) },
    )
  let synced = stream.sync(writer)
  stream.close(writer)
  case walked, synced {
    Error(_), _ -> Error(Failed(ledger.SourceUnreadable))
    Ok(Error(stop)), _ -> Error(stop)
    Ok(Ok(_)), Error(_) -> Error(Failed(ledger.StorageFailed))
    Ok(Ok(collected)), Ok(Nil) -> Ok(collected)
  }
}

/// One staged row on its way through the worker.
type Pending {
  Pending(
    line: Int,
    value: trace_value.Value,
    count: Int,
    replies: Dict(Int, worker.Reply),
  )
}

type Scan {
  Scan(
    worker: worker.Worker,
    known: secrets.Known,
    numbering: secrets.Numbering,
    batch: Int,
    items: List(#(Int, Int, worker.Item)),
    bytes: Int,
    pending: List(Pending),
    done: Int,
    total: Int,
    written: Int,
    lines: Int,
    findings: Int,
    categories: Dict(String, Int),
    trace: stream.Writer,
    index: stream.Writer,
    /// Findings of written rows not yet recorded.
    unrecorded: List(ledger.Finding),
  )
}

fn scan(
  context: Context,
  model: model.Files,
  directory: String,
  collected: Collected,
) -> Result(archive.Scanned, Stop) {
  use _ <- result.try(cancelled(context))
  context.report(Progress(Scanning, 0, collected.total))
  use known <- result.try(
    secrets.load(context.home)
    |> result.replace_error(Failed(ledger.CredentialsUnreadable)),
  )
  use running <- result.try(worker.start(model, context.cancel))
  let opened = {
    use trace <- result.try(
      stream.create(albedo_file.join(directory, files.trace_name)),
    )
    use index <- result.map(
      stream.create(albedo_file.join(directory, files.index_name)),
    )
    #(trace, index)
  }
  case opened {
    Error(_) -> {
      worker.kill(running)
      Error(Failed(ledger.StorageFailed))
    }
    Ok(#(trace_writer, index_writer)) -> {
      let state =
        Scan(
          worker: running,
          known:,
          numbering: secrets.numbering(),
          batch: 0,
          items: [],
          bytes: 0,
          pending: [],
          done: 0,
          total: collected.total,
          written: 0,
          lines: 0,
          findings: 0,
          categories: dict.new(),
          trace: trace_writer,
          index: index_writer,
          unrecorded: [],
        )
      let staging = albedo_file.join(directory, staging_name)
      let result = {
        use state <- result.try(read_staged(context, staging, 0, 1, state))
        use state <- result.try(flush(context, state))
        use _ <- result.try(case state.pending {
          [] -> Ok(Nil)
          _ -> Error(Failed(ledger.Internal))
        })
        use _ <- result.try(
          stream.write(state.index, <<state.written:64>>)
          |> result.replace_error(Failed(ledger.StorageFailed)),
        )
        use _ <- result.try(
          stream.sync(state.trace)
          |> result.replace_error(Failed(ledger.StorageFailed)),
        )
        Ok(state)
      }
      stream.close(trace_writer)
      stream.close(index_writer)
      case result {
        Ok(state) -> {
          worker.stop(state.worker)
          Ok(archive.Scanned(
            rules_version: running.rules_version,
            lines: state.lines,
            findings: state.findings,
            categories: state.categories,
            omissions: collected.omissions,
            total: collected.total,
          ))
        }
        Error(stop) -> {
          worker.kill(running)
          Error(stop)
        }
      }
    }
  }
}

fn read_staged(
  context: Context,
  staging: String,
  offset: Int,
  line: Int,
  state: Scan,
) -> Result(Scan, Stop) {
  case albedo_file.read_range(staging, offset, 4) {
    Error(_) -> Error(Failed(ledger.StorageFailed))
    Ok(<<>>) -> Ok(state)
    Ok(<<size:32>>) -> {
      use body <- result.try(
        albedo_file.read_range(staging, offset + 4, size)
        |> result.replace_error(Failed(ledger.StorageFailed)),
      )
      use value <- result.try(
        json.parse_bits(body, trace_value.staging_decoder())
        |> result.replace_error(Failed(ledger.Internal)),
      )
      use state <- result.try(add_row(context, state, line, value))
      read_staged(context, staging, offset + 4 + size, line + 1, state)
    }
    Ok(_) -> Error(Failed(ledger.Internal))
  }
}

/// Marks the row's known secrets and queues its texts, flushing full
/// batches.
fn add_row(
  context: Context,
  state: Scan,
  line: Int,
  value: trace_value.Value,
) -> Result(Scan, Stop) {
  let texts = trace_value.texts(value)
  let pending = Pending(line, value, list.length(texts), dict.new())
  let state = Scan(..state, pending: list.append(state.pending, [pending]))
  use #(state, _) <- result.try(
    list.try_fold(texts, #(state, 0), fn(acc, text) {
      let #(state, index) = acc
      let #(marked, numbering) =
        secrets.mark(state.known, state.numbering, text)
      let state = Scan(..state, numbering:)
      let size = string.code_unit_size(marked.text)
      use <- bool.guard(
        size > trace_value.text_limit,
        Error(Failed(ledger.TooLarge)),
      )
      let item =
        worker.Item(
          key: int.to_string(line) <> "." <> int.to_string(index),
          text: marked.text,
          keeps: marked.keeps,
        )
      use state <- result.try(
        case
          state.items != []
          && {
            list.length(state.items) >= batch_items
            || state.bytes + size > batch_bytes
          }
        {
          True -> flush(context, state)
          False -> Ok(state)
        },
      )
      Ok(#(
        Scan(
          ..state,
          items: [#(line, index, item), ..state.items],
          bytes: state.bytes + size,
        ),
        index + 1,
      ))
    }),
  )
  case texts {
    [] -> emit(context, state)
    _ -> Ok(state)
  }
}

/// `row` with `reply` filed under `index`, when it is row `line`.
fn file_reply(
  row: Pending,
  line: Int,
  index: Int,
  reply: worker.Reply,
) -> Pending {
  use <- bool.guard(row.line != line, row)
  Pending(..row, replies: dict.insert(row.replies, index, reply))
}

/// Sends the queued items, files the replies with their rows, and writes
/// every row that is complete.
fn flush(context: Context, state: Scan) -> Result(Scan, Stop) {
  use _ <- result.try(cancelled(context))
  case state.items {
    [] -> emit(context, state)
    queued -> {
      let queued = list.reverse(queued)
      let items = list.map(queued, fn(entry) { entry.2 })
      let batch = state.batch + 1
      let before = state.done
      use replies <- result.try(
        worker.redact(state.worker, batch, items, context.cancel, fn(done) {
          context.report(Progress(Scanning, before + done, state.total))
        }),
      )
      use _ <- result.try(
        case
          list.any(replies, fn(reply) {
            secrets.survives(state.known, reply.text)
          })
        {
          True -> Error(Failed(ledger.KnownSecretSurvived))
          False -> Ok(Nil)
        },
      )
      let sent =
        list.fold(items, 0, fn(sum, item) { sum + scalars.length(item.text) })
      let filed =
        list.zip(queued, replies)
        |> list.fold(state.pending, fn(pending, pair) {
          let #(#(line, index, _), reply) = pair
          list.map(pending, file_reply(_, line, index, reply))
        })
      context.report(Progress(Scanning, before + sent, state.total))
      emit(
        context,
        Scan(
          ..state,
          batch:,
          items: [],
          bytes: 0,
          pending: filed,
          done: before + sent,
        ),
      )
    }
  }
}

/// Writes the complete rows at the front of the queue, in order, and
/// records their findings.
fn emit(context: Context, state: Scan) -> Result(Scan, Stop) {
  let ready = case state.pending {
    [row, ..rest] ->
      case dict.size(row.replies) == row.count {
        True -> Ok(#(row, rest))
        False -> Error(Nil)
      }
    [] -> Error(Nil)
  }
  case ready {
    Ok(#(row, rest)) -> {
      use state <- result.try(write_row(Scan(..state, pending: rest), row))
      emit(context, state)
    }
    Error(Nil) ->
      case
        ledger.add_findings(context.storage, context.job.id, state.unrecorded)
      {
        Ok(Nil) -> Ok(Scan(..state, unrecorded: []))
        Error(_) -> Error(Failed(ledger.StorageFailed))
      }
  }
}

fn write_row(state: Scan, row: Pending) -> Result(Scan, Stop) {
  let replies = case row.count {
    0 -> []
    _ ->
      dict.to_list(row.replies)
      |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
      |> list.map(fn(pair) { pair.1 })
  }
  use #(value, placed) <- result.try(
    trace_value.rebuild(row.value, list.map(replies, fn(reply) { reply.text }))
    |> result.map_error(fn(error) {
      case error {
        trace_value.Collision -> Failed(ledger.KeyCollision)
        trace_value.Mismatch -> Failed(ledger.Internal)
      }
    }),
  )
  let text = json.to_string(trace_value.to_json(value))
  use <- bool.guard(
    secrets.survives(state.known, text),
    Error(Failed(ledger.KnownSecretSurvived)),
  )
  let bytes = <<text:utf8, "\n":utf8>>
  let written = state.written + bit_array.byte_size(bytes)
  use <- bool.guard(
    written > archive.limit,
    Error(Failed(ledger.TraceTooLarge)),
  )
  use _ <- result.try(
    stream.write(state.trace, bytes)
    |> result.replace_error(Failed(ledger.StorageFailed)),
  )
  use _ <- result.try(
    stream.write(state.index, <<state.written:64>>)
    |> result.replace_error(Failed(ledger.StorageFailed)),
  )
  let findings =
    list.zip(placed, replies)
    |> list.flat_map(fn(pair) {
      let #(at, reply) = pair
      list.map(reply.spans, fn(span) { #(at, span) })
    })
    |> list.index_map(fn(pair, ord) {
      let #(at, span) = pair
      ledger.Finding(
        line: row.line,
        ord:,
        path: at.path,
        key: at.key,
        category: span.category,
        source: worker.source_name(span.source),
        start: span.start,
        end: span.end,
      )
    })
  Ok(
    Scan(
      ..state,
      written:,
      lines: state.lines + 1,
      findings: state.findings + list.length(findings),
      categories: list.fold(findings, state.categories, fn(counts, finding) {
        dict.upsert(counts, finding.category, fn(count) {
          option.unwrap(count, 0) + 1
        })
      }),
      unrecorded: list.append(state.unrecorded, findings),
    ),
  )
}
