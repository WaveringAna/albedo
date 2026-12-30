//// A work item a person adds through the work service reaches the session
//// it names as one note, read at its next turn ahead of the prompt, without
//// starting a turn of its own; a session that cannot take the note makes
//// the notification `failed` while the item is still saved. Every item a
//// response carries lists its assigned sessions, the primary first.
////
//// Defects: a note that wakes the model, arrives after the prompt that
//// followed it, is wrapped twice, or is lost; a refused note reported as
//// queued; a session list that drops a member or loses its order.
//// The service runs on the in-process turn harness
//// with the real inbox and session; the daemon only adds the HTTP listener,
//// which `extension_service_test.py` covers. Workspace scoping is the work
//// ledger model's (`composition/work_test`).

import albedo/kernel/commands/jobs
import albedo/records/storage/inbox
import albedo/runtime
import albedo/support/turn_harness as h
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_ext_work/extension as work_extension
import albedo_ext_work/ledger as work
import albedo_ext_work/service
import albedo_model as types
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api
import albedo_sdk/session_control
import albedo_wire.{Keep}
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

fn daemon(harness: h.Harness) -> extension.Daemon {
  extension.Daemon(
    harness.home,
    inbox.extension_inbox(),
    fn(_, _, _) { Error("no upstream") },
    empty_list,
    fn(_) { empty_list },
    fn(_) { fn(_, _) { None } },
    fn(_) { True },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn() { Error("unused") },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Ok(None) },
    command_context,
    fn(_) { Ok(session_control.RunningState(True)) },
    unavailable,
    jobs.capability(harness.home),
    locations.capability(),
    worktree.origins(),
    fn(_) { Error("no worktrees") },
    fn(_) { dict.new() },
    fn() { Error("no agent relay") },
    extension.unscoped(runtime.ledger(harness.host)),
  )
}

fn command_context(session: String) -> command.Context {
  command.Context(
    fn(_) { panic as "no session state is read" },
    session,
    unavailable,
  )
}

/// Add an item through the service; its notification's state.
fn add(harness: h.Harness, body: json.Json) -> String {
  let req =
    request.new()
    |> request.set_method(http.Post)
    |> request.set_query([#("workspace", harness.workspace)])
    |> request.set_header("content-type", "application/json")
    |> request.set_body(bit_array.from_string(json.to_string(body)))
  let response =
    http_api.dispatch(service.routes(), daemon(harness), ["items"], req)
  assert response.status == 201
  let assert mist.Bytes(tree) = response.body
  let assert Ok(body) = bytes_tree.to_bit_array(tree) |> bit_array.to_string
  let assert Ok(state) =
    json.parse(body, decode.at(["notification", "state"], decode.string))
  state
}

pub fn an_added_item_reaches_the_next_turn_as_one_note_test() -> Nil {
  let harness = h.start([h.text("noted")], [work_extension.extension()])
  assert add(
      harness,
      json.object([
        #("title", json.string("write the release notes")),
        #("session_id", json.string(harness.id)),
      ]),
    )
    == "queued"
  assert add(
      harness,
      json.object([
        #("title", json.string("notify nobody")),
        #("notify_session_id", json.string("missing-session")),
      ]),
    )
    == "failed"
  h.idle(harness, 20_000)
  assert h.requests(harness) == []
  let _ = h.say(harness, "anything new on the ledger?")
  h.idle(harness, 20_000)
  let assert [request] = h.requests(harness)
  let texts =
    list.filter_map(request.input, fn(input) {
      case input {
        types.User(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  let assert [note] =
    list.filter(texts, string.contains(_, "write the release notes"))
  assert list.length(string.split(note, "<system-note")) == 2
  let sent = string.join(texts, "\n")
  let assert Ok(#(before, _)) =
    string.split_once(sent, "anything new on the ledger?")
  assert string.contains(before, "write the release notes")
  assert !string.contains(sent, "notify nobody")
  h.stop(harness)
}

pub fn the_work_page_lists_the_whole_group_test() -> Nil {
  let harness = h.start([], [work_extension.extension()])
  let ledger = extension.unscoped(runtime.ledger(harness.host))
  let cwd = harness.workspace
  let origins = worktree.origins()
  let assert Ok(item) = work.create(ledger, origins, cwd, "release", "", None)
  let sessions = [harness.id, "reviewer"]
  let assert Ok(_) =
    work.update(ledger, origins, cwd, work.assign(item, sessions, Keep))
  let req =
    request.new()
    |> request.set_query([#("workspace", cwd)])
    |> request.set_body(<<>>)
  let page =
    http_api.dispatch(service.routes(), daemon(harness), ["items"], req)
  let assert mist.Bytes(tree) = page.body
  let assert Ok(body) = bytes_tree.to_bit_array(tree) |> bit_array.to_string
  let row = {
    use first <- decode.field("session_id", decode.string)
    use all <- decode.field("session_ids", decode.list(decode.string))
    decode.success(#(first, all))
  }
  let items = decode.list(decode.field("value", row, decode.success))
  assert json.parse(body, decode.at(["items"], items))
    == Ok([#(harness.id, sessions)])
  h.stop(harness)
}

fn empty_list(_: a, _: b) -> List(c) {
  []
}

fn unavailable() -> Result(a, Nil) {
  Error(Nil)
}
