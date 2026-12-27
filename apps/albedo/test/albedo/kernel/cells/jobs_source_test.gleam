//// A job page shows the source of the cell it ran, bounded so a long cell
//// cannot swell every page that reads it. The bound is in characters
//// (Unicode scalars), so a multibyte source is never cut inside one. Read
//// here from a released kernel's saved job book, through the same
//// `kernel_jobs` capability the job routes use.

import albedo/kernel/commands/jobs
import albedo/support/scratch
import albedo_bytes/scalars
import albedo_file
import albedo_property
import albedo_sdk/kernel as sdk_kernel
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import qcheck

/// A saved book holding one finished cell job with `source`.
fn saved_book(home: String, source: String) -> Nil {
  let job =
    json.object([
      #("id", json.string("cell-1")),
      #("command", json.string("a long cell")),
      #("state", json.string("exited")),
      #("exit_code", json.int(0)),
      #("timed_out", json.bool(False)),
      #("service", json.bool(False)),
      #("kind", json.string("cell")),
      #("started_at", json.int(1)),
      #("ended_at", json.int(2)),
      #("bytes", json.int(0)),
      #("spill", json.null()),
      #("spilled", json.int(0)),
      #("tail", json.null()),
      #("source", json.string(source)),
    ])
  let path = home <> "/kernels/s.state.jobs.json"
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) =
    albedo_file.write_private(path, <<
      json.to_string(json.object([#("jobs", json.preprocessed_array([job]))])):utf8,
    >>)
  Nil
}

pub fn a_job_page_bounds_its_cell_source_in_characters_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let read = jobs.capability(home).read
  let chunk =
    qcheck.from_generators(qcheck.return("x"), [
      qcheck.return("é"),
      qcheck.return("€"),
      qcheck.return("🙂"),
    ])
  let length =
    qcheck.from_generators(
      qcheck.bounded_int(
        sdk_kernel.max_job_source - 3,
        sdk_kernel.max_job_source + 3,
      ),
      [qcheck.bounded_int(0, 40_000)],
    )
  use <- cleaned(home)
  use #(chunks, count) <- albedo_property.run(
    40,
    qcheck.tuple2(qcheck.fixed_length_list_from(chunk, 4), length),
  )
  let source =
    string.repeat(string.concat(chunks), count / 4 + 1)
    |> scalars.take(count)
  saved_book(home, source)
  let assert Ok(page) = read("s", None, "cell-1", None, 65_536)
  let expected = scalars.take(source, sdk_kernel.max_job_source)
  assert page.source == Some(expected)
  assert string.starts_with(source, expected)
  Nil
}

fn cleaned(home: String, body: fn() -> Nil) -> Nil {
  body()
  scratch.cleanup(home)
}
