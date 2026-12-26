//// What a finished scan becomes: the redaction report, the manifest, and the
//// ZIP archive of both beside the redacted trace. Each is checked for known
//// credentials once more before it is written.

import albedo_clock
import albedo_ext_export/files
import albedo_ext_export/ledger
import albedo_ext_export/model
import albedo_ext_export/secrets
import albedo_ext_export/stop.{type Stop, Failed}
import albedo_file
import albedo_file/stream
import albedo_file/zip
import albedo_sdk/storage
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// The largest archive an export writes.
pub const limit = 2_147_483_648

/// What a scan wrote to the redacted trace.
pub type Scanned {
  Scanned(
    rules_version: String,
    lines: Int,
    findings: Int,
    categories: Dict(String, Int),
    omissions: Dict(String, Int),
    total: Int,
  )
}

/// Writes the report and the manifest beside the trace, and the archive of
/// all three, checking each for known values once more.
pub fn write(
  storage: storage.Storage,
  job: ledger.Job,
  home: String,
  scanned: Scanned,
) -> Result(ledger.Published, Stop) {
  let directory = files.directory(home, job.id)
  use known <- result.try(
    secrets.load(home)
    |> result.replace_error(Failed(ledger.CredentialsUnreadable)),
  )
  let failed = fn(_) { Failed(ledger.StorageFailed) }
  let categories = sorted_counts(scanned.categories)
  let omissions = sorted_counts(scanned.omissions)
  let trace_path = albedo_file.join(directory, files.trace_name)
  let report_path = albedo_file.join(directory, files.report_name)
  let manifest_path = albedo_file.join(directory, files.manifest_name)
  let archive_path = albedo_file.join(directory, files.archive_name)
  use _ <- result.try(write_report(
    storage,
    job.id,
    known,
    report_path,
    scanned,
    categories,
  ))
  use trace_entry <- result.try(entry(files.trace_name, trace_path))
  use report_entry <- result.try(entry(files.report_name, report_path))
  let pinned = model.pinned()
  let manifest =
    json.object([
      #("schema", json.string("albedo.trace-export/1")),
      #("export_id", json.string(job.id)),
      #("session_id", json.string(job.bounds.session)),
      #("scope", json.string(ledger.scope_name(job.bounds.scope))),
      #("created_at", json.string(albedo_clock.format_rfc3339(job.created_at))),
      #(
        "bounds",
        json.object([
          #("first", json.int(job.bounds.first)),
          #("upper", json.int(job.bounds.upper)),
          #("request_upper", json.int(job.bounds.request_upper)),
        ]),
      ),
      #(
        "producer",
        json.object([
          #("name", json.string("albedo")),
          #("extension", json.string("export")),
          #("trace_schema", json.int(1)),
        ]),
      ),
      #(
        "model",
        json.object([
          #("repository", json.string(pinned.repository)),
          #("revision", json.string(pinned.revision)),
          #("rules_version", json.string(scanned.rules_version)),
        ]),
      ),
      #("offset_unit", json.string("unicode_scalar")),
      #("offsets_refer_to", json.string("redacted_value")),
      #(
        "counts",
        json.object([
          #("lines", json.int(scanned.lines)),
          #("findings", json.int(scanned.findings)),
        ]),
      ),
      #("categories", counts_json(categories, "category")),
      #("omissions", counts_json(omissions, "kind")),
      #("entries", json.preprocessed_array([trace_entry.1, report_entry.1])),
    ])
    |> json.to_string
  use <- bool.guard(
    secrets.survives(known, manifest),
    Error(Failed(ledger.KnownSecretSurvived)),
  )
  use writer <- result.try(
    stream.create(manifest_path) |> result.map_error(failed),
  )
  let wrote = stream.write(writer, <<manifest:utf8>>)
  let synced = stream.sync(writer)
  stream.close(writer)
  use _ <- result.try(wrote |> result.map_error(failed))
  use _ <- result.try(synced |> result.map_error(failed))
  use _ <- result.try(
    zip.store(archive_path, [
      zip.Entry(files.trace_name, trace_path),
      zip.Entry(files.report_name, report_path),
      zip.Entry(files.manifest_name, manifest_path),
    ])
    |> result.map_error(fn(error) {
      case error {
        zip.TooLarge -> Failed(ledger.TraceTooLarge)
        _ -> Failed(ledger.StorageFailed)
      }
    }),
  )
  use bytes <- result.try(
    stream.size(archive_path)
    |> result.replace_error(Failed(ledger.StorageFailed)),
  )
  use <- bool.guard(bytes > limit, Error(Failed(ledger.TraceTooLarge)))
  use sha256 <- result.try(
    stream.sha256(archive_path)
    |> result.replace_error(Failed(ledger.StorageFailed)),
  )
  Ok(ledger.Published(
    findings: scanned.findings,
    categories:,
    omissions:,
    archive_bytes: bytes,
    archive_sha256: sha256,
    rules_version: scanned.rules_version,
    lines: scanned.lines,
    scanned: scanned.total,
  ))
}

fn entry(name: String, path: String) -> Result(#(String, json.Json), Stop) {
  let failed = Failed(ledger.StorageFailed)
  use bytes <- result.try(stream.size(path) |> result.replace_error(failed))
  use sha256 <- result.try(stream.sha256(path) |> result.replace_error(failed))
  Ok(#(
    name,
    json.object([
      #("name", json.string(name)),
      #("bytes", json.int(bytes)),
      #("sha256", json.string(sha256)),
    ]),
  ))
}

fn sorted_counts(counts: Dict(String, Int)) -> List(#(String, Int)) {
  dict.to_list(counts) |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

fn counts_json(counts: List(#(String, Int)), field: String) -> json.Json {
  json.array(counts, fn(pair) {
    json.object([#(field, json.string(pair.0)), #("count", json.int(pair.1))])
  })
}

/// Writes the report, its findings read back from the ledger page by page.
fn write_report(
  storage: storage.Storage,
  id: String,
  known: secrets.Known,
  path: String,
  scanned: Scanned,
  categories: List(#(String, Int)),
) -> Result(Nil, Stop) {
  let failed = Failed(ledger.StorageFailed)
  use writer <- result.try(stream.create(path) |> result.replace_error(failed))
  let head =
    json.to_string(
      json.object([
        #("schema", json.string("albedo.trace-export.report/1")),
        #("offset_unit", json.string("unicode_scalar")),
        #("offsets_refer_to", json.string("redacted_value")),
        #("findings", json.int(scanned.findings)),
        #("categories", counts_json(categories, "category")),
      ]),
    )
  // The head is a closed object: drop its closing brace, one byte, to
  // append the items array.
  let head = <<head:utf8>>
  let head =
    bit_array.slice(head, 0, bit_array.byte_size(head) - 1)
    |> result.unwrap(head)
  let written = {
    use _ <- result.try(
      stream.write(writer, <<head:bits, ",\"items\":[":utf8>>)
      |> result.replace_error(failed),
    )
    use _ <- result.try(report_items(storage, id, known, writer, #(0, -1), True))
    use _ <- result.try(
      stream.write(writer, <<"]}":utf8>>) |> result.replace_error(failed),
    )
    stream.sync(writer) |> result.replace_error(failed)
  }
  stream.close(writer)
  written
}

fn report_items(
  storage: storage.Storage,
  id: String,
  known: secrets.Known,
  writer: stream.Writer,
  after: #(Int, Int),
  first: Bool,
) -> Result(Nil, Stop) {
  let failed = Failed(ledger.StorageFailed)
  use #(page, more) <- result.try(
    ledger.findings(storage, id, 1, after, 500)
    |> result.replace_error(failed),
  )
  let text =
    page
    |> list.map(fn(finding) { json.to_string(ledger.finding_json(finding)) })
    |> string.join(",")
  let text = case first || text == "" {
    True -> text
    False -> "," <> text
  }
  use <- bool.guard(
    secrets.survives(known, text),
    Error(Failed(ledger.KnownSecretSurvived)),
  )
  use _ <- result.try(
    stream.write(writer, <<text:utf8>>) |> result.replace_error(failed),
  )
  case more, list.last(page) {
    True, Ok(last) ->
      report_items(storage, id, known, writer, #(last.line, last.ord), False)
    _, _ -> Ok(Nil)
  }
}
