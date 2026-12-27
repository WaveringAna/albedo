//// A private control reply can hold invitation codes or diagnostics.
//// Browser responses expose only the operation's declared data.

import albedo/http/http_mesh
import albedo/platform/mesh/control
import albedo/support/scratch
import albedo_json
import albedo_property
import albedo_protect
import gleam/bit_array
import gleam/bytes_tree
import gleam/http.{Post, Put}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import mist
import qcheck

const board = "12345678-9abc-4def-8123-123456789abc"

const mesh = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

const machine =
  "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

fn body(reply: response.Response(mist.ResponseData)) -> BitArray {
  let assert mist.Bytes(tree) = reply.body
  bytes_tree.to_bit_array(tree)
}

pub fn listing_keeps_pairing_routes_but_never_invitations_test() -> Nil {
  let public =
    "\"mesh\":\""
    <> mesh
    <> "\",\"self\":{\"id\":\""
    <> machine
    <> "\",\"name\":\"here\"},\"peers\":[{\"id\":\""
    <> string.repeat("c", 64)
    <> "\",\"name\":\"away\",\"online\":true,\"endpoint\":\""
    <> string.repeat("d", 64)
    <> "\",\"relay\":\"https://relay.test\"}]"
  let private =
    "{\"ok\":true,\"pending\":[{\"code\":\"12345678\"}]," <> public <> "}"
  let req = request.new() |> request.set_body(<<>>)
  let reply =
    http_mesh.machines(req, fn(command) {
      assert command == control.Machines
      Ok(bit_array.from_string(private))
    })
  assert reply.status == 200
  let assert Ok(expected) =
    albedo_json.decode(bit_array.from_string("{" <> public <> "}"))
  assert albedo_json.decode(body(reply)) == Ok(expected)
}

fn put(base: json.Json, value: json.Json) -> request.Request(BitArray) {
  let update =
    json.object([
      #("mesh", json.string(mesh)),
      #("self", json.string(machine)),
      #("base", base),
      #("value", value),
    ])
  request.new()
  |> request.set_method(Put)
  |> request.set_header("content-type", "application/json")
  |> request.set_body(bit_array.from_string(json.to_string(update)))
}

pub fn delete_requires_both_a_base_and_the_observed_machine_test() -> Nil {
  use number <- albedo_property.run(50, qcheck.bounded_int(1, 100_000))
  let base = int.to_string(number) <> ":" <> machine
  let remove = put(json.string(base), json.null())
  let reply =
    http_mesh.board(remove, board, fn(command) {
      let assert control.Save(id, change) = command
      assert id == board
      assert #(change.mesh, change.self) == #(mesh, machine)
      assert #(change.base, change.value) == #(Some(base), None)
      Ok(<<"{\"ok\":false,\"status\":409,\"error\":\"private\"}":utf8>>)
    })
  assert reply.status == 409
  let assert Ok(text) = bit_array.to_string(body(reply))
  assert !string.contains(text, "private")
  let reject = fn(_) { panic as "invalid change reached the controller" }
  assert http_mesh.board(put(json.null(), json.null()), board, reject).status
    == 400
  let invalid = put(json.string("0" <> base), json.null())
  assert http_mesh.board(invalid, board, reject).status == 400
  assert http_mesh.board(remove, string.uppercase(board), reject).status == 400
}

fn board_value(name: String, fields: List(#(String, json.Json))) -> json.Json {
  let layout =
    json.object([
      #("windows", json.object([])),
      #("floats", json.array([], json.string)),
      #(
        "root",
        json.object([
          #("kind", json.string("canvas")),
          #("name", json.string(name)),
        ]),
      ),
      ..fields
    ])
  json.object([#("name", json.string("canvas")), #("layout", layout)])
}

pub fn a_board_read_preserves_null_and_absent_layout_keys_test() -> Nil {
  use name <- albedo_property.run(60, qcheck.string())
  let original =
    board_value(name, [#("left", json.null()), #("away", json.object([]))])
  let fields = [
    #("id", json.string(board)),
    #("revision", json.string("1:" <> machine)),
    #("deleted", json.bool(False)),
    #("value", original),
  ]
  let controller =
    json.object([
      #("ok", json.bool(True)),
      #("mesh", json.string(mesh)),
      ..fields
    ])
  let req = request.new() |> request.set_body(<<>>)
  let reply =
    http_mesh.board(req, board, fn(command) {
      assert command == control.Board(board)
      Ok(bit_array.from_string(json.to_string(controller)))
    })
  assert reply.status == 200
  let assert Ok(expected) =
    albedo_json.decode(
      bit_array.from_string(json.to_string(json.object(fields))),
    )
  assert albedo_json.decode(body(reply)) == Ok(expected)
}

pub fn a_save_cannot_select_another_control_operation_test() -> Nil {
  let req = put(json.null(), board_value("notes", []))
  let malicious =
    request.set_body(req, case req.body {
      <<"{":utf8, rest:bytes>> -> <<"{\"op\":\"dial\",":utf8, rest:bits>>
      _ -> panic as "expected an object"
    })
  let reject = fn(_) { panic as "unexpected command" }
  assert http_mesh.board(malicious, board, reject).status == 400
}

pub fn value_budget_counts_utf8_and_excludes_the_envelope_test() -> Nil {
  let home = scratch.directory("mesh-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let exchange = control.exchange(home, _)
  let value = board_value(_, [])
  let overhead = string.code_unit_size(json.to_string(value("")))
  let note = string.repeat("x", 524_288 - overhead - 2) <> "é"
  // A value at the limit passes admission and reaches the disabled service.
  let exact = put(json.null(), value(note))
  assert http_mesh.board(exact, board, exchange).status == 404
  let over = put(json.null(), value(note <> "x"))
  assert http_mesh.board(over, board, exchange).status == 413
}

pub fn checkpoints_exclude_forwarded_and_browser_requests_test() -> Nil {
  let req = request.new() |> request.set_method(Post)
  let path = ["server", "mesh", "checkpoints", board]
  assert !http_mesh.forbidden_checkpoint(req, path)
  list.each(["Origin", "x-albedo-mesh-peer", "X-Albedo-Iroh-Signer"], fn(name) {
    let forwarded = request.set_header(req, name, "1")
    assert http_mesh.forbidden_checkpoint(forwarded, path)
    assert !http_mesh.forbidden_checkpoint(forwarded, [
      "server",
      "mesh",
      "handoff",
    ])
  })
}

fn change(method: http.Method, body: String) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(method)
  |> request.set_header("content-type", "application/json")
  |> request.set_body(bit_array.from_string(body))
}

pub fn checkpoint_review_cannot_silently_replace_actor_validation_test() -> Nil {
  let session = "{\"session\":\"" <> board <> "\""
  let generation = ",\"generation\":\"AAAAAAAAAAAAAAAAAAAAAA\""
  let review = ",\"acknowledged\":true"
  let export = fn(_, _, _) { panic as "invalid checkpoint" }
  let conflict = change(Post, session <> generation <> review <> "}")
  assert http_mesh.checkpoint(conflict, board, export).status == 400
  let req = change(Post, session <> review <> "}")
  assert http_mesh.checkpoint(req, "-", export).status == 400
  let accepted =
    http_mesh.checkpoint(req, board, fn(id, actor, acknowledged) {
      assert #(id, actor, acknowledged) == #(board, None, True)
      Ok(#("{}", "{}"))
    })
  assert accepted.status == 200
  let automatic = change(Post, session <> generation <> "}")
  let sealed =
    http_mesh.checkpoint(automatic, board, fn(_, actor, acknowledged) {
      assert actor == Some("AAAAAAAAAAAAAAAAAAAAAA")
      assert !acknowledged
      Ok(#("{}", "{}"))
    })
  assert sealed.status == 200
}

pub fn replication_can_stop_but_not_run_a_different_command_test() -> Nil {
  let reject = fn(_) { panic as "invalid policy reached the controller" }
  let malicious = change(Put, "{\"peers\":[],\"op\":\"dial\"}")
  assert http_mesh.replicate(malicious, "s", reject).status == 400
  let stop = change(Put, "{\"peers\":[]}")
  let result =
    http_mesh.replicate(stop, "s", fn(command) {
      assert command == control.Replicate("s", [])
      Ok(<<
        "{\"ok\":true,\"session\":\"s\",\"owner\":\"":utf8,
        machine:utf8,
        "\",\"peers\":[]}":utf8,
      >>)
    })
  assert result.status == 200
}

pub fn copy_pages_bind_owner_session_and_content_test() -> Nil {
  let req = request.new() |> request.set_body(<<>>)
  let page = request.set_query(req, [#("offset", "32768"), #("blob", mesh)])
  let reply = fn(command) {
    let assert control.Replica(_, _, 32_768, control.Blob(digest)) = command
    assert digest == mesh
    let fields =
      "\"owner\":\""
      <> machine
      <> "\",\"session\":\"s\",\"name\":\"saved\","
      <> "\"read_only\":true,\"count\":1,\"high_water\":2,\"synced_at\":3,"
      <> "\"data\":\"YQ==\",\"next\":null"
    Ok(<<"{\"ok\":true,":utf8, fields:utf8, "}":utf8>>)
  }
  assert http_mesh.replica(page, machine, "s", reply).status == 200
  let absent = fn(_) { Ok(<<"{\"ok\":false,\"status\":404}":utf8>>) }
  assert http_mesh.replica(page, machine, "s", absent).status == 404
  assert http_mesh.replica(page, mesh, "s", reply).status == 503
  assert http_mesh.replica(page, machine, "t", reply).status == 503
  let reject = fn(_) { panic as "invalid page reached the controller" }
  assert http_mesh.replica(page, "laptop", "s", reject).status == 400
  list.each(
    [#("offset", "-1"), #("offset", "268435457"), #("blob", "../path")],
    fn(field) {
      let bad = request.set_query(req, [field])
      assert http_mesh.replica(bad, machine, "s", reject).status == 400
    },
  )
}

pub fn handoff_binds_the_source_and_reports_an_incomplete_checkout_test() -> Nil {
  let reject = fn(_) { panic as "unauthorized git command" }
  let workspace = fn(id) {
    assert id == "s"
    Ok("/source")
  }
  let status = "{\"session\":\"s\",\"op\":\"git-status\""
  let override = change(Post, status <> ",\"source_cwd\":\"/elsewhere\"}")
  assert http_mesh.handoff(override, workspace, reject).status == 400
  let remote = fn(_) { Ok("host:/source") }
  assert http_mesh.handoff(change(Post, status <> "}"), remote, reject).status
    == 400
  let handoff = fn(consent) {
    change(
      Post,
      "{\"session\":\"s\",\"op\":\"git-handoff\",\"cwd\":\"/new\","
        <> "\"repo\":\"/repo\",\"target\":\"away\",\"branch\":\"albedo/test\","
        <> "\"head\":\""
        <> machine
        <> "\",\"status_id\":\""
        <> mesh
        <> "\","
        <> "\"paths\":[],\"consent\":"
        <> consent
        <> "}",
    )
  }
  assert http_mesh.handoff(handoff("false"), workspace, reject).status == 400
  let reply =
    http_mesh.handoff(handoff("true"), workspace, fn(command) {
      let assert control.GitHandoff("/source", request) = command
      assert request.cwd == "/new"
      assert request.status_id == mesh
      Ok(<<
        "{\"ok\":false,\"status\":400,\"error\":\"pushed abc; restore unconfirmed\"}":utf8,
      >>)
    })
  assert reply.status == 400
  let assert Ok(text) = bit_array.to_string(body(reply))
  assert string.contains(text, "pushed abc")
}
