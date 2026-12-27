//// A journal date the binding's pattern accepts with a final newline (PCRE's
//// `$` matches before one) names the same day file as the plain date.
//// Catches an entry written to a file whose name carries the newline, which
//// the journal's own listing, export and transfer never read.

import albedo_ext_memory/files
import gleam/list
import gleeunit/should

pub fn a_date_with_a_final_newline_writes_that_days_file_test() -> Nil {
  let workspace = "/tmp/journal-date-newline"
  let assert Ok(_) = files.journal(workspace, "2026-11-19", "first")
  let assert Ok(_) = files.journal(workspace, "2026-11-19\n", "second")
  let assert Ok(#(documents, _)) = files.documents([workspace])
  list.map(documents, fn(document) { #(document.1, document.2) })
  |> should.equal([#("journal/2026-11-19.md", "first\n\nsecond\n")])
  let assert Ok(snapshot) = files.export_snapshot(workspace)
  snapshot.files
  |> should.equal([#("journal/2026-11-19.md", "first\n\nsecond\n")])
}
