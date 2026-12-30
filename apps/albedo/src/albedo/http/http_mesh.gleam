//// Authenticated mesh operations. Only a local daemon client may export
//// a recovery checkpoint or change which computers are linked.

import albedo/http/http_api
import albedo/http/http_iroh
import albedo/platform/mesh/control
import albedo/platform/refusal
import albedo/records/storage/sessions/session_lookup
import albedo/records/transfer/moves
import albedo/runtime
import albedo/session/registry
import albedo_bytes
import albedo_json
import albedo_sdk/http_api as sdk
import albedo_sdk/storage
import albedo_wire
import albedo_wire/server as wire
import albedo_wire_params as params
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{Put}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist.{type ResponseData}

pub const body_limit = 1_048_576

pub fn machines(
  req: Request(BitArray),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use _ <- result.try(sdk.empty_body(req))
    call(
      exchange,
      control.Machines,
      machines_decoder(),
      wire.encode_mesh_machines,
    )
  })
}

/// The linked computers, and the one asking to join. A home that never linked
/// one has no controller to ask.
pub fn membership(
  req: Request(BitArray),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use _ <- result.try(sdk.empty_body(req))
    case exchange(control.Machines) {
      Error(refusal.ResourceNotFound) ->
        Ok(sdk.reply(
          200,
          wire.encode_mesh_membership(
            wire.MeshMembership(
              enabled: False,
              self: None,
              peers: [],
              pending: [],
            ),
          ),
        ))
      reply ->
        call(
          fn(_) { reply },
          control.Machines,
          membership_decoder(),
          wire.encode_mesh_membership,
        )
    }
  })
}

pub fn invite(
  req: Request(BitArray),
  enable: fn(Option(String)) -> Result(Nil, String),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use body <- result.try(sdk.schema_body(
      req,
      wire.mesh_invitation_request_decoder(),
    ))
    use Nil <- result.try(enable(body.name) |> result.map_error(sdk.invalid))
    let ticket = {
      use ticket <- decode.field("ticket", albedo_wire.text_range(1, 4096))
      use expires_at <- decode.field("expires_at", decode.int)
      decode.success(wire.MeshInvitation(ticket:, expires_at:))
    }
    call(exchange, control.Invite, ticket, wire.encode_mesh_invitation)
  })
}

pub fn join(
  req: Request(BitArray),
  enable: fn(Option(String)) -> Result(Nil, String),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use body <- result.try(sdk.schema_body(
      req,
      wire.mesh_join_request_decoder(),
    ))
    use Nil <- result.try(enable(body.name) |> result.map_error(sdk.invalid))
    let command = control.Join(string.trim(body.ticket))
    call(exchange, command, join_decoder(), wire.encode_mesh_join)
  })
}

pub fn accept(
  req: Request(BitArray),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use body <- result.try(sdk.schema_body(
      req,
      wire.mesh_accept_request_decoder(),
    ))
    let command = control.Accept(body.code)
    call(exchange, command, machine_decoder(), wire.encode_mesh_machine)
  })
}

pub fn remove(
  req: Request(BitArray),
  id: String,
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use _ <- result.try(sdk.empty_body(req))
    use <- bool.guard(
      !http_iroh.endpoint_id(id),
      Error(sdk.invalid("invalid machine ID")),
    )
    let command = control.Revoke(id)
    call(exchange, command, machine_decoder(), wire.encode_mesh_machine)
  })
}

// The mesh proxy adds a local bearer to peer traffic, so bearer validation
// alone cannot distinguish it from the controller on this machine.
pub fn local_only(req: Request(body), path: List(String)) -> Bool {
  let blocked = case path {
    // Paired operators still pass through the companion's signer check.
    ["server", "mesh", "membership", ..] -> ["origin", "x-albedo-mesh-peer"]
    ["server", "mesh", "checkpoints", ..] -> [
      "origin",
      "x-albedo-mesh-peer",
      http_iroh.signer_header,
    ]
    _ -> []
  }
  use <- bool.guard(blocked == [], False)
  list.any(req.headers, fn(header) {
    list.contains(blocked, string.lowercase(header.0))
  })
}

fn valid_generation(value: String) -> Bool {
  use <- bool.guard(string.code_unit_size(value) != 22, False)
  case albedo_bytes.base64_url_decode(value) {
    Ok(bytes) -> bit_array.base64_url_encode(bytes, False) == value
    Error(_) -> False
  }
}

pub fn checkpoint(
  req: Request(BitArray),
  transfer_id: String,
  export: fn(String, Option(String), Bool) ->
    Result(#(String, String), refusal.Refusal),
) -> Response(ResponseData) {
  http_api.answer({
    use body <- result.try(sdk.schema_body(
      req,
      wire.mesh_checkpoint_request_decoder(),
    ))
    use <- bool.guard(
      !uuid(transfer_id) || !uuid(body.session),
      Error(sdk.invalid(
        "checkpoint requires lowercase session and transfer UUIDs",
      )),
    )
    let acknowledged = body.acknowledged == Some(True)
    use _ <- result.try(case body.generation {
      Some(generation) -> {
        use <- bool.guard(
          acknowledged,
          Error(sdk.invalid("omit generation for operator review")),
        )
        use <- bool.guard(
          !valid_generation(generation),
          Error(sdk.invalid("invalid actor generation")),
        )
        Ok(Nil)
      }
      None -> Ok(Nil)
    })
    use #(manifest, activation) <- result.try(
      export(body.session, body.generation, acknowledged)
      |> result.map_error(refusal.failure),
    )
    let value = wire.MeshCheckpoint(manifest:, activation:)
    Ok(sdk.reply(200, wire.encode_mesh_checkpoint(value)))
  })
}

pub fn replicas(
  req: Request(BitArray),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use _ <- result.try(sdk.empty_body(req))
    call(exchange, control.Replicas, index_decoder(), wire.encode_mesh_replicas)
  })
}

pub fn replica(
  req: Request(BitArray),
  owner: String,
  session: String,
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use query <- result.try(sdk.decode_query_request(
      req,
      params.decode_get_mesh_replica_query,
    ))
    use _ <- result.try(sdk.empty_body(req))
    use <- bool.guard(
      !http_iroh.endpoint_id(owner),
      Error(sdk.invalid("invalid owner ID")),
    )
    use view <- result.try(replica_view(query))
    call(
      exchange,
      control.Replica(owner, session, query.offset, view),
      page_decoder(owner, session, view),
      wire.encode_mesh_replica_page,
    )
  })
}

fn replica_view(
  query: params.GetMeshReplicaQuery,
) -> Result(control.View, sdk.Failure) {
  case query.blob, query.view {
    None, None -> Ok(control.History)
    None, Some(_) -> Ok(control.Artifacts)
    Some(digest), None -> Ok(control.Blob(digest))
    Some(_), Some(_) ->
      Error(sdk.invalid("expected either view=artifacts or a blob digest"))
  }
}

pub fn replicate(
  req: Request(BitArray),
  session: String,
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use body <- result.try(sdk.schema_body(
      req,
      wire.mesh_replication_request_decoder(),
    ))
    call(
      exchange,
      control.Replicate(session, body.peers),
      replication_decoder(session),
      wire.encode_mesh_replication,
    )
  })
}

pub fn source_workspace(
  registry: Subject(registry.Message),
  session: String,
) -> Result(String, refusal.Refusal) {
  use host <- result.try(registry.host(registry))
  let ledger = runtime.ledger(host)
  use info <- result.try(session_lookup.info(storage.host(ledger), session))
  use moved <- result.try(moves.moved(ledger, session) |> refusal.storage)
  case moved {
    Some(record) -> Error(refusal.SessionMoved(moves.refusal(record).detail))
    None -> Ok(info.cwd)
  }
}

pub fn handoff(
  req: Request(BitArray),
  workspace: fn(String) -> Result(String, refusal.Refusal),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use request <- result.try(sdk.schema_body(
      req,
      wire.mesh_handoff_request_decoder(),
    ))
    use session <- result.try(case request {
      wire.MeshHandoffRequestGitStatus(status) -> Ok(status.session)
      wire.MeshHandoffRequestGitCopies(copies) -> Ok(copies.session)
      wire.MeshHandoffRequestGitHandoff(change) -> {
        use <- bool.guard(
          !change.consent,
          Error(sdk.invalid("push consent required")),
        )
        Ok(change.session)
      }
    })
    use source <- result.try(
      workspace(session) |> result.map_error(refusal.failure),
    )
    use <- bool.guard(
      !string.starts_with(source, "/"),
      Error(sdk.invalid("handoff requires a local workspace")),
    )
    case request {
      wire.MeshHandoffRequestGitStatus(status) ->
        call(
          exchange,
          control.GitStatus(source, status),
          status_decoder(),
          wire.encode_mesh_git_status,
        )
      wire.MeshHandoffRequestGitCopies(copies) ->
        call(
          exchange,
          control.GitCopies(source, copies),
          copies_decoder(),
          wire.encode_mesh_git_copies,
        )
      wire.MeshHandoffRequestGitHandoff(change) ->
        call(
          exchange,
          control.GitHandoff(source, change),
          handoff_decoder(),
          wire.encode_mesh_git_handoff,
        )
    }
  })
}

pub fn boards(
  req: Request(BitArray),
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use _ <- result.try(sdk.empty_body(req))
    call(exchange, control.Boards, boards_decoder(), wire.encode_mesh_boards)
  })
}

pub fn board(
  req: Request(BitArray),
  id: String,
  exchange: control.Exchange,
) -> Response(ResponseData) {
  http_api.answer({
    use <- bool.guard(!uuid(id), Error(sdk.invalid("invalid board ID")))
    use command <- result.try(case req.method {
      Put -> save(req, id)
      _ -> sdk.empty_body(req) |> result.replace(control.Board(id))
    })
    call(exchange, command, board_decoder(id), wire.encode_mesh_board)
  })
}

fn save(
  req: Request(BitArray),
  id: String,
) -> Result(control.Command, sdk.Failure) {
  use change <- result.try(sdk.schema_body(req, wire.mesh_board_save_decoder()))
  use <- bool.guard(
    !http_iroh.endpoint_id(change.mesh) || !http_iroh.endpoint_id(change.self),
    Error(sdk.invalid("invalid mesh or machine ID")),
  )
  use <- bool.guard(
    change.base == None && change.value == None,
    Error(sdk.invalid("deleting a board requires its revision")),
  )
  use _ <- result.try(case change.base {
    None -> Ok(Nil)
    Some(base) -> {
      use <- bool.guard(
        !revision(base),
        Error(sdk.invalid("invalid board revision")),
      )
      Ok(Nil)
    }
  })
  case change.value {
    Some(value) -> {
      use <- bool.guard(
        dict.is_empty(value.layout.root),
        Error(sdk.invalid("missing board root")),
      )
      Ok(control.Save(id, change))
    }
    None -> Ok(control.Save(id, change))
  }
}

fn uuid(id: String) -> Bool {
  use <- bool.guard(string.code_unit_size(id) != 36, False)
  case bit_array.from_string(id) {
    <<
      _:bytes-size(8),
      "-":utf8,
      _:bytes-size(4),
      "-":utf8,
      _:bytes-size(4),
      "-":utf8,
      _:bytes-size(4),
      "-":utf8,
      _:bytes-size(12),
    >> -> {
      let hex = string.replace(id, "-", "")
      string.code_unit_size(hex) == 32
      && string.lowercase(hex) == hex
      && result.is_ok(bit_array.base16_decode(hex))
    }
    _ -> False
  }
}

fn revision(text: String) -> Bool {
  use <- bool.guard(string.code_unit_size(text) > 83, False)
  case string.split_once(text, ":") {
    Ok(#(count, owner)) -> {
      use <- bool.guard(!http_iroh.endpoint_id(owner), False)
      case int.parse(count) {
        Ok(number) -> number > 0 && int.to_string(number) == count
        Error(_) -> False
      }
    }
    Error(_) -> False
  }
}

fn call(
  exchange: control.Exchange,
  command: control.Command,
  decoder: decode.Decoder(a),
  encode: fn(a) -> json.Json,
) -> Result(Response(ResponseData), sdk.Failure) {
  use bytes <- result.try(
    exchange(command) |> result.map_error(refusal.failure),
  )
  let malformed = refusal.unavailable("invalid mesh controller reply")
  use raw <- result.try(
    albedo_json.decode(bytes) |> result.replace_error(malformed),
  )
  let reply = {
    use ok <- decode.field("ok", decode.bool)
    case ok {
      True -> decode.map(decoder, Ok)
      False -> decode.map(controller_failure(command), Error)
    }
  }
  use answer <- result.try(
    decode.run(raw, reply) |> result.replace_error(malformed),
  )
  case answer {
    Ok(value) -> Ok(sdk.reply(200, encode(value)))
    Error(reason) -> Error(reason)
  }
}

fn controller_failure(command: control.Command) -> decode.Decoder(sdk.Failure) {
  use status <- decode.optional_field("status", 0, decode.int)
  use detail <- decode.optional_field("error", "", decode.string)
  let failure = case command, status {
    // Only Git's explicit refusals carry a public diagnostic. It identifies
    // any push that completed before a failed checkout.
    control.GitStatus(..), 400
    | control.GitCopies(..), 400
    | control.GitHandoff(..), 400
    -> sdk.invalid(sdk.scalar_prefix(detail, 4096))
    control.Invite, 0
    | control.Join(_), 0
    | control.Accept(_), 0
    | control.Revoke(_), 0
    ->
      sdk.invalid(case detail {
        "" -> "the other computer did not answer"
        _ -> sdk.scalar_prefix(detail, 500)
      })
    control.Save(..), 400 -> sdk.invalid("invalid board update")
    control.Save(..), 409 -> refusal.failure(refusal.MeshBoardConflict)
    control.Replicate(..), 0 ->
      sdk.invalid("check the local session, peers and replica limit")
    control.Replica(..), 0 -> refusal.unavailable("saved copy unavailable")
    _, 404 -> refusal.failure(refusal.ResourceNotFound)
    _, 413 -> refusal.failure(refusal.RequestBodyTooLarge)
    _, _ -> refusal.unavailable("mesh controller unavailable")
  }
  decode.success(failure)
}

fn machine_decoder() -> decode.Decoder(wire.MeshMachine) {
  use id <- decode.field("id", endpoint_decoder())
  use name <- decode.field("name", decode.string)
  decode.success(wire.MeshMachine(id:, name:))
}

fn peer_decoder() -> decode.Decoder(wire.MeshPeer) {
  use member <- decode.then(machine_decoder())
  use online <- decode.field("online", decode.bool)
  use endpoint <- decode.optional_field(
    "endpoint",
    None,
    decode.map(decode.string, Some),
  )
  use relay <- decode.optional_field(
    "relay",
    None,
    decode.map(decode.string, Some),
  )
  decode.success(wire.MeshPeer(
    id: member.id,
    name: member.name,
    online:,
    endpoint:,
    relay:,
  ))
}

fn join_decoder() -> decode.Decoder(wire.MeshJoin) {
  use machine <- decode.then(machine_decoder())
  use code <- decode.field("code", decode.string)
  decode.success(wire.MeshJoin(id: machine.id, name: machine.name, code:))
}

fn membership_decoder() -> decode.Decoder(wire.MeshMembership) {
  use self <- decode.field("self", machine_decoder())
  use peers <- decode.field("peers", decode.list(peer_decoder()))
  use pending <- decode.field("pending", decode.list(join_decoder()))
  decode.success(wire.MeshMembership(
    enabled: True,
    self: Some(self),
    peers:,
    pending:,
  ))
}

// Only these fields leave the daemon. In particular, the controller also
// returns pending invitations and their confirmation codes, which only
// `membership` passes on.
fn machines_decoder() -> decode.Decoder(wire.MeshMachines) {
  use mesh <- decode.field("mesh", decode.string)
  use self <- decode.field("self", machine_decoder())
  use peers <- decode.field("peers", decode.list(peer_decoder()))
  decode.success(wire.MeshMachines(mesh:, self:, peers:))
}

fn endpoint_decoder() -> decode.Decoder(String) {
  use value <- decode.then(decode.string)
  case http_iroh.endpoint_id(value) {
    True -> decode.success(value)
    False -> decode.failure(value, "full machine ID")
  }
}

fn summary_decoder() -> decode.Decoder(wire.MeshReplica) {
  use owner <- decode.field("owner", endpoint_decoder())
  use session <- decode.field("session", albedo_wire.text_range(1, 512))
  use name <- decode.field("name", albedo_wire.text_max(64))
  use synced_at <- decode.field("synced_at", albedo_wire.integer(Some(0), None))
  use high_water <- decode.field(
    "high_water",
    albedo_wire.integer(Some(0), None),
  )
  use count <- decode.optional_field(
    "count",
    None,
    decode.map(albedo_wire.integer(Some(0), None), Some),
  )
  use read_only <- decode.field("read_only", decode.bool)
  let summary =
    wire.MeshReplica(
      owner:,
      session:,
      name:,
      synced_at:,
      high_water:,
      count:,
      read_only:,
    )
  case read_only {
    True -> decode.success(summary)
    False -> decode.failure(summary, "read-only copy")
  }
}

fn offer_decoder() -> decode.Decoder(wire.MeshReplicaOffer) {
  use session <- decode.field("session", albedo_wire.text_range(1, 512))
  use peers <- decode.field(
    "peers",
    albedo_wire.list_max(endpoint_decoder(), 32),
  )
  decode.success(wire.MeshReplicaOffer(session:, peers:))
}

fn index_decoder() -> decode.Decoder(wire.MeshReplicas) {
  use replicas <- decode.field(
    "replicas",
    albedo_wire.list_max(summary_decoder(), 32),
  )
  use offers <- decode.field(
    "offers",
    albedo_wire.list_max(offer_decoder(), 32),
  )
  use failed <- decode.field("failed", decode.list(endpoint_decoder()))
  decode.success(wire.MeshReplicas(replicas:, offers:, failed:))
}

fn page_decoder(
  owner: String,
  session: String,
  view: control.View,
) -> decode.Decoder(wire.MeshReplicaPage) {
  use copy <- decode.then(summary_decoder())
  use next <- decode.field(
    "next",
    decode.optional(albedo_wire.integer(Some(0), Some(268_435_456))),
  )
  use #(items, data) <- decode.then(case view {
    control.Blob(_) -> {
      use data <- decode.field("data", albedo_wire.text_max(43_692))
      decode.success(#(None, Some(data)))
    }
    control.History | control.Artifacts -> {
      let item = decode.dict(decode.string, decode.dynamic)
      use items <- decode.field("items", albedo_wire.list_max(item, 100))
      decode.success(#(Some(items), None))
    }
  })
  let page =
    wire.MeshReplicaPage(
      owner:,
      session:,
      name: copy.name,
      synced_at: copy.synced_at,
      high_water: copy.high_water,
      count: copy.count,
      read_only: True,
      next:,
      items:,
      data:,
    )
  case owner == copy.owner && session == copy.session {
    True -> decode.success(page)
    False -> decode.failure(page, "matching copy")
  }
}

fn replication_decoder(
  expected: String,
) -> decode.Decoder(wire.MeshReplication) {
  use owner <- decode.field("owner", endpoint_decoder())
  use offer <- decode.then(offer_decoder())
  let saved =
    wire.MeshReplication(owner:, session: offer.session, peers: offer.peers)
  case offer.session == expected {
    True -> decode.success(saved)
    False -> decode.failure(saved, "matching session")
  }
}

fn status_decoder() -> decode.Decoder(wire.MeshGitStatus) {
  use head <- decode.field("head", decode.string)
  use dirty <- decode.field("dirty", decode.list(decode.string))
  use untracked <- decode.field("untracked", decode.list(decode.string))
  use kept <- decode.field("kept", decode.list(decode.string))
  use unpushed <- decode.field("unpushed", albedo_wire.integer(Some(0), None))
  use status_id <- decode.field("status_id", decode.string)
  use cwd <- decode.field("cwd", decode.string)
  use remote <- decode.field("remote", decode.string)
  decode.success(wire.MeshGitStatus(
    head:,
    dirty:,
    untracked:,
    kept:,
    unpushed:,
    status_id:,
    cwd:,
    remote:,
  ))
}

fn copies_decoder() -> decode.Decoder(wire.MeshGitCopies) {
  let copy = {
    use repo <- decode.field("repo", decode.string)
    use branch <- decode.field("branch", decode.optional(decode.string))
    decode.success(wire.MeshGitCopy(repo:, branch:))
  }
  let computer = {
    use id <- decode.field("id", endpoint_decoder())
    use copy <- decode.field("copy", decode.optional(copy))
    use parent <- decode.field("parent", decode.string)
    decode.success(wire.MeshGitComputer(id:, copy:, parent:))
  }
  use remote <- decode.field("remote", decode.string)
  use computers <- decode.field("computers", decode.list(computer))
  decode.success(wire.MeshGitCopies(remote:, computers:))
}

fn handoff_decoder() -> decode.Decoder(wire.MeshGitHandoff) {
  use commit <- decode.field("commit", decode.string)
  use branch <- decode.field("branch", decode.string)
  use target <- decode.field("target", endpoint_decoder())
  use cwd <- decode.field("cwd", decode.string)
  use remote <- decode.field("remote", decode.string)
  decode.success(wire.MeshGitHandoff(commit:, branch:, target:, cwd:, remote:))
}

fn head_decoder() -> decode.Decoder(wire.MeshBoardHead) {
  use id <- decode.field("id", decode.string)
  use revision <- decode.field("revision", decode.string)
  use deleted <- decode.field("deleted", decode.bool)
  decode.success(wire.MeshBoardHead(id:, revision:, deleted:))
}

fn boards_decoder() -> decode.Decoder(wire.MeshBoards) {
  use mesh <- decode.field("mesh", decode.string)
  use self <- decode.field("self", decode.string)
  use boards <- decode.field("boards", decode.list(head_decoder()))
  decode.success(wire.MeshBoards(mesh:, self:, boards:))
}

fn board_decoder(expected: String) -> decode.Decoder(wire.MeshBoard) {
  use head <- decode.then(head_decoder())
  use value <- decode.field(
    "value",
    decode.optional(wire.mesh_board_value_decoder()),
  )
  let board =
    wire.MeshBoard(
      id: head.id,
      revision: head.revision,
      deleted: head.deleted,
      value:,
    )
  case head.id == expected && head.deleted == { value == None } {
    True -> decode.success(board)
    False -> decode.failure(board, "matching board and deletion state")
  }
}
