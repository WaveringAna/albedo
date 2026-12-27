//// One command per connection to this home's mesh controller. The controller
//// owns membership and stored copies. Never retry a write on a lost reply.

import albedo/platform/refusal.{type Refusal}
import albedo_file
import albedo_file/info as file_info
import albedo_ports/unix_socket
import albedo_process/within
import albedo_sdk/http_api
import albedo_wire/server as wire
import gleam/bool
import gleam/bytes_tree
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

const connect_ms = 5000

const line_bytes = 1_048_576

pub type Command {
  Machines
  FailoverEnter(session: String, generation: String)
  Replicas
  Replica(owner: String, session: String, offset: Int, view: View)
  Replicate(session: String, peers: List(String))
  GitStatus(source: String, request: wire.MeshGitStatusRequest)
  GitHandoff(source: String, request: wire.MeshGitHandoffRequest)
  Boards
  Board(id: String)
  Save(id: String, change: wire.MeshBoardSave)
}

pub type View {
  History
  Artifacts
  Blob(digest: String)
}

pub type Exchange =
  fn(Command) -> Result(BitArray, Refusal)

@internal
pub fn enabled(flag: String) -> Bool {
  case file_info.read_link(flag) {
    Ok(file_info.Info(kind: file_info.Regular, mode:, ..)) ->
      int.bitwise_and(mode, 0o777) == 0o600
    _ -> False
  }
}

fn git(
  op: String,
  source: String,
  session: String,
  remote: Option(String),
  fields: List(#(String, json.Json)),
) -> json.Json {
  let fields = case remote {
    Some(name) -> [#("remote", json.string(name)), ..fields]
    None -> fields
  }
  json.object([
    #("op", json.string(op)),
    #("source_cwd", json.string(source)),
    #("session", json.string(session)),
    ..fields
  ])
}

fn view_fields(view: View) -> List(#(String, json.Json)) {
  case view {
    History -> []
    Artifacts -> [#("view", json.string("artifacts"))]
    Blob(digest) -> [#("blob", json.string(digest))]
  }
}

fn payload(command: Command) -> Result(json.Json, Refusal) {
  case command {
    Machines -> Ok(json.object([#("op", json.string("machines"))]))
    FailoverEnter(session, generation) ->
      Ok(
        json.object([
          #("op", json.string("failover-enter")),
          #("generation", json.string(generation)),
          #("session", json.string(session)),
        ]),
      )
    Replicas -> Ok(json.object([#("op", json.string("replicas"))]))
    Replica(owner, session, offset, view) -> {
      Ok(
        json.object([
          #("op", json.string("replica")),
          #("owner", json.string(owner)),
          #("session", json.string(session)),
          #("offset", json.int(offset)),
          ..view_fields(view)
        ]),
      )
    }
    Replicate(session, peers) ->
      Ok(
        json.object([
          #("op", json.string("replicate")),
          #("session", json.string(session)),
          #("peers", json.array(peers, json.string)),
        ]),
      )
    GitStatus(source, req) ->
      Ok(git("git-status", source, req.session, req.remote, []))
    GitHandoff(source, req) ->
      Ok(
        git("git-handoff", source, req.session, req.remote, [
          #("target", json.string(req.target)),
          #("repo", json.string(req.repo)),
          #("cwd", json.string(req.cwd)),
          #("branch", json.string(req.branch)),
          #("paths", json.array(req.paths, json.string)),
          #("head", json.string(req.head)),
          #("status_id", json.string(req.status_id)),
          #("consent", json.bool(req.consent)),
        ]),
      )
    Boards -> Ok(json.object([#("op", json.string("boards"))]))
    Board(id) ->
      Ok(
        json.object([
          #("op", json.string("board")),
          #("id", json.string(id)),
        ]),
      )
    Save(id, change) -> {
      let value = json.nullable(change.value, wire.encode_mesh_board_value)
      use <- bool.guard(
        http_api.encoded_size(value) > 524_288,
        Error(refusal.RequestBodyTooLarge),
      )
      Ok(
        json.object([
          #("op", json.string("board-save")),
          #("id", json.string(id)),
          #("mesh", json.string(change.mesh)),
          #("self", json.string(change.self)),
          #("base", json.nullable(change.base, json.string)),
          #("value", value),
        ]),
      )
    }
  }
}

/// The document in `mesh/browser.json`, where the controller reads this
/// daemon's pairing signers and the endpoint that serves them.
@internal
pub fn browser_announcement(
  enabled: Bool,
  signers: List(String),
  endpoint: Option(#(String, String)),
) -> json.Json {
  let address = case endpoint {
    Some(#(id, relay)) -> [
      #("endpoint", json.string(id)),
      #("relay", json.string(relay)),
    ]
    None -> []
  }
  json.object([
    #("enabled", json.bool(enabled)),
    #("signers", json.array(signers, json.string)),
    ..address
  ])
}

pub fn exchange(home: String, command: Command) -> Result(BitArray, Refusal) {
  use data <- result.try(payload(command))
  let wait_ms = case command {
    GitStatus(..) -> 90_000
    GitHandoff(..) -> 180_000
    _ -> connect_ms
  }
  let unavailable = case command {
    GitHandoff(..) ->
      refusal.Unavailable(
        "Handoff outcome unknown. Check the remote branch and destination before retrying.",
      )
    _ -> refusal.Unavailable("mesh controller unavailable")
  }
  // Include the socket write in the deadline. The helper owns the socket,
  // so it also closes on timeout, even if the controller stops reading.
  within.run(wait_ms, fn() {
    use <- bool.guard(
      !enabled(albedo_file.join(home, "mesh/enabled")),
      Error(refusal.ResourceNotFound),
    )
    let path = albedo_file.join(home, "mesh/control.sock")
    use socket <- result.try(
      unix_socket.connect(path, line_bytes, connect_ms)
      |> result.replace_error(unavailable),
    )
    let reply = send(socket, data, wait_ms)
    unix_socket.close(socket)
    result.replace_error(reply, unavailable)
  })
  |> result.unwrap(Error(unavailable))
}

fn send(
  socket: unix_socket.Socket,
  data: json.Json,
  wait_ms: Int,
) -> Result(BitArray, Nil) {
  let line =
    json.to_string_tree(data)
    |> bytes_tree.from_string_tree
    |> bytes_tree.append_string("\n")
  use _ <- result.try(
    unix_socket.send(socket, line) |> result.replace_error(Nil),
  )
  unix_socket.ready(socket)
  let event =
    process.new_selector()
    |> unix_socket.select(socket, fn(event) { event })
    |> process.selector_receive(wait_ms)
  case event {
    Ok(unix_socket.Line(bytes, True)) -> Ok(bytes)
    // An incomplete line already filled the entire buffer.
    _ -> Error(Nil)
  }
}
