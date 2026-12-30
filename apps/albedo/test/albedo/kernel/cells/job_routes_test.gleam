//// The run extension's job routes over a session's job book: what a viewer
//// reads of a job's output, page by page, and the codes for what the routes
//// cannot serve. The book here is the one a released kernel saved, read
//// through the same `kernel_jobs` capability as a live one; a live kernel's
//// answers are the kernel's own (test/harness). E2E reached these through a
//// daemon, a fake model turn and a running job.

import albedo/kernel/commands/jobs
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_ext_run/service
import albedo_file
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/session_control
import albedo_sdk/store
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import mist

const output = "first é\nsecond 漢\n"

/// Session `s` has one finished job, `j1`, whose whole output is `output`.
fn saved_book(home: String) -> Nil {
  let job =
    json.object([
      #("id", json.string("j1")),
      #("command", json.string("printf")),
      #("state", json.string("exited")),
      #("exit_code", json.int(0)),
      #("timed_out", json.bool(False)),
      #("service", json.bool(False)),
      #("started_at", json.int(1)),
      #("ended_at", json.int(2)),
      #("bytes", json.int(string.code_unit_size(output))),
      #("spill", json.null()),
      #("spilled", json.int(0)),
      #("tail", json.string(bit_array.base64_encode(<<output:utf8>>, True))),
    ])
  let path = home <> "/kernels/s.state.jobs.json"
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) =
    albedo_file.write_private(path, <<
      json.to_string(json.object([#("jobs", json.preprocessed_array([job]))])):utf8,
    >>)
  Nil
}

/// A daemon whose sessions read their books with no kernel attached, and
/// whose kernels know only job `j1`.
fn daemon(home: String, ledger: store.Store) -> extension.Daemon {
  extension.Daemon(
    home,
    inbox.extension_inbox(),
    fn(_, _, _) { Error("no upstream") },
    empty_catalog,
    fn(_) { empty_catalog },
    fn(_) { fn(_, _) { None } },
    fn(_) { True },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn() { Error("unused") },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Ok(None) },
    job_session,
    fn(_) { Ok(session_control.RunningState(True)) },
    unavailable,
    jobs.capability(home),
    locations.capability(),
    worktree.origins(),
    fn(_) { Error("no worktrees") },
    fn(_) { dict.new() },
    fn() { Error("no agent relay") },
    extension.unscoped(ledger),
  )
}

type Answer {
  Answer(status: Int, body: String)
}

fn call(
  daemon: extension.Daemon,
  method: http.Method,
  path: List(String),
  query: List(#(String, String)),
) -> Answer {
  let req =
    request.new()
    |> request.set_method(method)
    |> request.set_body(<<>>)
    |> request.set_query(query)
  case service.dispatch(daemon, path, req) {
    Error(api.Failure(status, code, _)) -> Answer(status, code)
    Ok(response) ->
      case response.body {
        mist.Bytes(tree) -> {
          let assert Ok(body) =
            bytes_tree.to_bit_array(tree) |> bit_array.to_string
          Answer(response.status, body)
        }
        _ -> panic as "a job route answered with a stream"
      }
  }
}

fn output_path(session: String, job: String) -> List(String) {
  ["sessions", session, "jobs", job, "output"]
}

/// A page's offset, end and text.
fn page(answer: Answer) -> #(Int, Int, String) {
  let assert Answer(200, body) = answer
  let assert Ok(page) =
    json.parse(body, {
      use offset <- decode.field("offset", decode.int)
      use next <- decode.field("next_offset", decode.int)
      use text <- decode.field("text", decode.string)
      decode.success(#(offset, next, text))
    })
  page
}

/// Four-byte pages from `offset` to the end, joined.
fn pages(daemon: extension.Daemon, offset: Int, shown: String) -> String {
  case offset < string.code_unit_size(output) {
    False -> shown
    True -> {
      let #(_, next, text) =
        page(
          call(daemon, http.Get, output_path("s", "j1"), [
            #("offset", string.inspect(offset)),
            #("limit", "4"),
          ]),
        )
      assert next > offset
      pages(daemon, next, shown <> text)
    }
  }
}

pub fn a_job_reads_page_by_page_and_refuses_what_it_cannot_serve_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  saved_book(home)
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let daemon = daemon(home, ledger)
  let size = string.code_unit_size(output)
  // Four-byte pages cut through characters and lose none of them.
  assert pages(daemon, 0, "") == output
  assert page(
      call(daemon, http.Get, output_path("s", "j1"), [
        #("offset", string.inspect(size)),
      ]),
    )
    == #(size, size, "")
  // With no offset a viewer opens on the end, starting after any character
  // the limit would cut: 13 bytes from the end falls inside "é".
  assert page(call(daemon, http.Get, output_path("s", "j1"), [#("limit", "4")]))
    == #(size - 4, size, "漢\n")
  assert page(
      call(daemon, http.Get, output_path("s", "j1"), [#("limit", "13")]),
    )
    == #(8, size, "\nsecond 漢\n")
  // What the routes cannot serve.
  assert call(daemon, http.Get, output_path("s", "missing"), [])
    == Answer(404, "job_not_found")
  [
    [#("limit", "3")],
    [#("limit", "65537")],
    [#("offset", "-1")],
    [#("since", "1")],
  ]
  |> list.each(fn(query) {
    let Answer(status, _) =
      call(daemon, http.Get, output_path("s", "j1"), query)
    assert status == 400 as string.inspect(query)
  })
  // Another session's book does not hold this session's job.
  assert call(daemon, http.Get, ["sessions", "other", "jobs", "recent"], [])
    == Answer(200, "{\"items\":[]}")
  assert call(daemon, http.Get, output_path("other", "j1"), [])
    == Answer(404, "job_not_found")
  // Stops.
  assert call(daemon, http.Post, ["sessions", "s", "jobs", "j1", "stop"], [])
    == Answer(200, "{\"stopped\":\"j1\"}")
  assert call(
      daemon,
      http.Post,
      ["sessions", "s", "jobs", "missing", "stop"],
      [],
    )
    == Answer(404, "job_not_found")
  assert store.close(ledger) == Ok(Nil)
  scratch.cleanup(home)
}

fn job_session(session: String) -> command.Context {
  let state = fn(op) {
    case op {
      command.KernelRead -> Ok(command.AttachedKernel(None))
      command.KernelStopJob("j1") -> Ok(command.JsonState(json.null()))
      command.KernelStopJob(_) -> Error(command.JobNotFound)
      _ -> panic as "the job routes asked for another operation"
    }
  }
  command.Context(state, session, unavailable)
}

fn empty_catalog(_: a, _: b) -> List(c) {
  []
}

fn unavailable() -> Result(Int, Nil) {
  Error(Nil)
}
