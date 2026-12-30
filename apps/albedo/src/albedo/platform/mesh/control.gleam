//// One command per connection to this home's mesh controller. The controller
//// owns membership and stored copies. Never retry a write on a lost reply.

import albedo/platform/refusal.{type Refusal}
import albedo_clock
import albedo_file
import albedo_file/info as file_info
import albedo_json
import albedo_ports/unix_socket
import albedo_process/within
import albedo_sdk/http_api
import albedo_wire/server as wire
import gleam/bool
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

const connect_ms = 5000

const line_bytes = 1_048_576

/// The daemon looks for the setup every second, then boots the controller.
const start_ms = 20_000

pub type Command {
  Machines
  Agents(machine: Option(String), search: json.Json)
  Invite
  Join(ticket: String)
  Accept(code: String)
  Revoke(id: String)
  FailoverEnter(session: String, generation: String)
  Replicas
  Replica(owner: String, session: String, offset: Int, view: View)
  Replicate(session: String, peers: List(String))
  GitStatus(source: String, request: wire.MeshGitStatusRequest)
  GitCopies(source: String, request: wire.MeshGitCopiesRequest)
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

fn handoff(req: wire.MeshGitHandoffRequest) -> List(#(String, json.Json)) {
  let repo = case req.repo {
    Some(repo) -> [#("repo", json.string(repo))]
    None -> []
  }
  [
    #("target", json.string(req.target)),
    #("cwd", json.string(req.cwd)),
    #("branch", json.string(req.branch)),
    #("paths", json.array(req.paths, json.string)),
    #("head", json.string(req.head)),
    #("status_id", json.string(req.status_id)),
    #("consent", json.bool(req.consent)),
    ..repo
  ]
}

fn member_change(op: String, field: String, value: String) -> json.Json {
  json.object([#("op", json.string(op)), #(field, json.string(value))])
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
    Agents(machine, search) ->
      Ok(
        json.object([
          #("op", json.string("agents")),
          #("machine", json.nullable(machine, json.string)),
          #("search", search),
        ]),
      )
    Invite -> Ok(json.object([#("op", json.string("invite"))]))
    Join(ticket) -> Ok(member_change("join", "ticket", ticket))
    Accept(code) -> Ok(member_change("accept", "code", code))
    Revoke(id) -> Ok(member_change("revoke", "name", id))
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
    GitCopies(source, req) ->
      Ok(git("git-copies", source, req.session, req.remote, []))
    GitHandoff(source, req) ->
      Ok(git("git-handoff", source, req.session, req.remote, handoff(req)))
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

/// Turns linking on for `home`, named `name` or after the host, and waits for
/// its controller to listen. A home that is on keeps the name it has. The
/// error is for the person who asked.
pub fn enable(home: String, name: Option(String)) -> Result(Nil, String) {
  use Nil <- result.try(setup(home, name))
  let socket = albedo_file.join(home, "mesh/control.sock")
  within.run(start_ms, fn() { listening(socket) })
  |> result.replace_error("the mesh service did not start; try again")
}

/// Writes the setup the daemon starts the controller from, unless there is one.
@internal
pub fn setup(home: String, name: Option(String)) -> Result(Nil, String) {
  let directory = albedo_file.join(home, "mesh")
  let flag = albedo_file.join(directory, "enabled")
  use <- bool.guard(enabled(flag), Ok(Nil))
  publish(home, directory, flag, name)
}

fn publish(
  home: String,
  directory: String,
  flag: String,
  name: Option(String),
) -> Result(Nil, String) {
  let _made = albedo_file.make_directory(directory)
  let _private = albedo_file.change_mode(directory, 0o700)
  use <- bool.guard(
    !private_directory(home) || !private_directory(directory),
    Error("run chmod 700 " <> home <> " first; other users can read it"),
  )
  let settings = case name {
    Some(name) -> [#("name", json.string(name))]
    None -> []
  }
  let draft = flag <> "." <> int.to_string(albedo_clock.system_ms())
  // The daemon polls for the file, so it appears complete, and another
  // client's setup stays.
  let linked = {
    use Nil <- result.try(
      albedo_file.write_private(draft, <<
        json.to_string(json.object(settings)):utf8,
      >>),
    )
    albedo_file.make_link(draft, flag)
  }
  albedo_file.delete(draft)
  case linked, enabled(flag) {
    _, True -> Ok(Nil)
    _, False -> Error("could not write " <> flag)
  }
}

fn private_directory(path: String) -> Bool {
  case file_info.read_link(path) {
    Ok(file_info.Info(kind: file_info.Directory, mode:, ..)) ->
      int.bitwise_and(mode, 0o077) == 0
    _ -> False
  }
}

fn listening(path: String) -> Nil {
  case unix_socket.connect(path, line_bytes, connect_ms) {
    Ok(socket) -> unix_socket.close(socket)
    Error(_) -> {
      albedo_clock.sleep(100)
      listening(path)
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

/// The peer lookup runs in the kernel caller, never inside the registry.
/// An unavailable mesh cannot hide local results; an explicit target must
/// never silently fall back to the local machine.
pub fn search_peers(
  home: String,
  machine: Option(String),
  search: json.Json,
) -> Result(Option(#(Bool, json.Json)), String) {
  let available = enabled(albedo_file.join(home, "mesh/enabled"))
  use <- bool.guard(!available && machine == None, Ok(None))
  let reply = case exchange(home, Agents(machine, search)) {
    Error(_) -> Error("mesh controller unavailable")
    Ok(bytes) ->
      albedo_json.decode(bytes)
      |> result.replace_error("invalid agent directory")
  }
  use <- bool.guard(machine == None && result.is_error(reply), Ok(None))
  use data <- result.try(reply)
  let decoder = {
    use ok <- decode.field("ok", decode.bool)
    case ok {
      True -> {
        use name <- decode.field("self", decode.string)
        use id <- decode.field("self_id", decode.string)
        let include = case machine {
          None -> True
          Some(target) -> target == name || target == id
        }
        decode.success(Ok(Some(#(include, albedo_json.to_json(data)))))
      }
      False -> decode.at(["error"], decode.string) |> decode.map(Error)
    }
  }
  decode.run(data, decoder) |> result.unwrap(Error("invalid agent directory"))
}

pub fn exchange(home: String, command: Command) -> Result(BitArray, Refusal) {
  use data <- result.try(payload(command))
  let wait_ms = case command {
    GitStatus(..) -> 90_000
    GitCopies(..) -> 30_000
    // Without a repository the other computer clones one.
    GitHandoff(request: wire.MeshGitHandoffRequest(repo: None, ..), ..) ->
      660_000
    GitHandoff(..) -> 180_000
    // The other computer answers these over the network.
    Join(_) | Accept(_) -> 45_000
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
    let limit = case command {
      Agents(..) -> 8 * line_bytes
      _ -> line_bytes
    }
    use socket <- result.try(
      unix_socket.connect(path, limit, connect_ms)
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
