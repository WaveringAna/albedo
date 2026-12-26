//// Where an export keeps its files: one private directory per job under the
//// home, holding the redacted trace, its line index, and what the archive
//// packs.

import albedo_file
import gleam/result

/// The fixed names of the archive's entries.
pub const trace_name = "trace.jsonl"

pub const report_name = "redaction-report.json"

pub const manifest_name = "manifest.json"

pub const archive_name = "archive.zip"

pub const index_name = "trace.index"

/// Every export's files.
pub fn jobs_root(home: String) -> String {
  albedo_file.join(albedo_file.join(home, "export"), "jobs")
}

pub fn directory(home: String, id: String) -> String {
  albedo_file.join(jobs_root(home), id)
}

pub fn path(home: String, id: String, name: String) -> String {
  albedo_file.join(directory(home, id), name)
}

/// The byte offset of line `line` (1-based) of the published trace, from
/// its index, and of the line after it.
pub fn line_offsets(
  home: String,
  id: String,
  line: Int,
) -> Result(#(Int, Int), Nil) {
  use bytes <- result.try(
    albedo_file.read_range(path(home, id, index_name), { line - 1 } * 8, 16)
    |> result.replace_error(Nil),
  )
  case bytes {
    <<start:64, end:64>> -> Ok(#(start, end))
    _ -> Error(Nil)
  }
}
