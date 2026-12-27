//// Which session spawned which, and the family operations extensions use. A
//// root session has no row; a child's row names its parent, the name its
//// siblings and parent address it by, and its depth. Names resolve only inside
//// a family: anything further away is addressed by session id, so a title
//// shared by two unrelated sessions cannot misdirect.
////
//// The daemon keeps the family tables, their schema, admission, limits,
//// closing, revisions, remote stubs and deletion claims in
//// `albedo/records/storage/sessions/family`, which runs every statement on them
//// (`core_tables.Family`). This module checks the caller's capabilities and
//// resolves addresses over those reads.

import albedo_bytes/scalars
import albedo_sdk/core_tables
import albedo_sdk/session_identity.{Address, Here, There} as identity
import albedo_sdk/storage
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// This module's path, as `capability.functions` names it.
const module = "albedo_sdk/family"

fn rows(db: storage.Storage) -> core_tables.Family {
  storage.core(db).family
}

/// Why a family address is refused.
pub type NameFailure {
  /// Not 1 to 32 lowercase ASCII letters, digits, hyphens or underscores.
  BadShape
  /// One of the addresses the family already uses: parent, self, all.
  Reserved(name: String)
}

/// The sentence shown to the person.
pub fn name_text(failure: NameFailure) -> String {
  case failure {
    BadShape -> "name must be 1-32 characters of a-z, 0-9, '-' or '_'"
    Reserved(name) -> "'" <> name <> "' is reserved"
  }
}

/// Validate a family address of 1 to 32 lowercase ASCII letters, digits,
/// hyphens, or underscores. Reject the reserved names parent, self, and all.
pub fn valid_name(name: String) -> Result(Nil, NameFailure) {
  let allowed = string.to_graphemes("abcdefghijklmnopqrstuvwxyz0123456789-_")
  case
    name != ""
    && scalars.length(name) <= 32
    && list.all(string.to_graphemes(name), list.contains(allowed, _))
  {
    False -> Error(BadShape)
    True ->
      case name {
        "parent" | "self" | "all" -> Error(Reserved(name))
        _ -> Ok(Nil)
      }
  }
}

/// Read the session ID that started a peer. Missing sessions and sessions
/// without a recorded initiator return `None`; database failures return errors.
/// It answers another session's ID, so it is gated under `Sessions`.
pub fn started_by(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(storage.permit(db, module, "started_by"))
  initiator(db, session)
}

/// `started_by` without the capability check, for `owns`, which answers
/// only whether `caller` started the session.
fn initiator(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  storage.reading(db, rows(db).started_by(_, session))
}

/// Whether `caller` is the target's parent or started it as a peer, so it may
/// stop, switch, close or restart it. Lookup failures do not grant ownership.
pub fn owns(db: storage.Storage, caller: String, target: String) -> Bool {
  case member(db, target), initiator(db, target) {
    Ok(Some(member)), _ if member.parent == caller -> True
    _, Ok(Some(owner)) if owner == caller -> True
    _, _ -> False
  }
}

/// Read free-form role metadata, or an empty string if the session is absent.
pub fn role(db: storage.Storage, session: String) -> Result(String, String) {
  storage.reading(db, rows(db).role(_, session))
  |> result.map(option.unwrap(_, ""))
}

/// Trim and save role metadata. Reject more than 512 Unicode scalar values.
/// This updates an existing session and does not create one.
pub fn set_role(
  db: storage.Storage,
  session: String,
  value: String,
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, module, "set_role"))
  let value = string.trim(value)
  case scalars.length(value) <= 512 {
    False -> Error("role is at most 512 characters")
    True -> storage.writing(db, rows(db).set_role(_, session, value))
  }
}

/// Read a child's family membership, or `None` when there is no family row.
/// The membership names the parent's session ID, so it is gated under
/// `Sessions`.
pub fn get(
  db: storage.Storage,
  session: String,
) -> Result(Option(identity.Member), String) {
  use _ <- result.try(storage.permit(db, module, "get"))
  member(db, session)
}

/// `get` without the capability check, for this module's own answers that
/// name no other session.
fn member(
  db: storage.Storage,
  session: String,
) -> Result(Option(identity.Member), String) {
  storage.reading(db, rows(db).member(_, session))
}

/// Trim and save the command that must pass before a child answers its parent.
/// Reject more than 4096 Unicode scalar values. An empty command clears it.
pub fn set_verifier(
  db: storage.Storage,
  session: String,
  command: String,
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, module, "set_verifier"))
  let command = string.trim(command)
  case scalars.length(command) <= 4096 {
    False -> Error("verifier is at most 4096 characters")
    True -> storage.writing(db, rows(db).set_verifier(_, session, command))
  }
}

/// Read the child's effective workspace and verifier as `#(cwd, command)`.
/// Return `None` when no nonempty verifier is recorded.
pub fn verifier(
  db: storage.Storage,
  session: String,
) -> Result(Option(#(String, String)), String) {
  storage.reading(db, rows(db).verifier(_, session))
}

/// List a parent's children in creation order, including closed children.
pub fn children(
  db: storage.Storage,
  parent: String,
) -> Result(List(identity.Member), String) {
  use _ <- result.try(storage.permit(db, module, "children"))
  storage.reading(db, rows(db).children(_, parent))
}

/// Read whether a child or peer is closed. A missing session returns an error.
pub fn closed(db: storage.Storage, session: String) -> Result(Bool, String) {
  case member(db, session) {
    Ok(Some(member)) -> Ok(member.closed)
    Ok(None) -> storage.snapshot(db, rows(db).peer_closed(_, session))
    Error(error) -> Error(error)
  }
}

/// Resolve a local address relative to `caller`: "parent", a session ID, or
/// the name of a child, a sibling, or the parent, searched in that order.
/// Return an error for an unresolved address. It turns a name into another
/// session's ID, so it is gated under `Sessions`.
pub fn resolve(
  db: storage.Storage,
  caller: String,
  to: String,
) -> Result(identity.Address, String) {
  use _ <- result.try(storage.permit(db, module, "resolve"))
  resolved(db, caller, to)
}

fn resolved(
  db: storage.Storage,
  caller: String,
  to: String,
) -> Result(identity.Address, String) {
  let family = rows(db)
  storage.snapshot(db, fn(connection) {
    use me <- result.try(family.member(connection, caller))
    let parent = option.map(me, fn(member) { member.parent })
    use by_id <- result.try(family.address(connection, to))
    case to, parent, by_id {
      "parent", None, _ -> Error("this session has no parent; it is a root")
      "parent", Some(id), _ ->
        Ok(Address(id, parent_name(family, connection, id)))
      _, _, Some(address) -> Ok(address)
      _, _, None -> resolve_by_name(family, connection, caller, parent, to)
    }
  })
}

fn resolve_by_name(
  family: core_tables.Family,
  connection: sqlight.Connection,
  caller: String,
  parent: Option(String),
  to: String,
) -> Result(identity.Address, String) {
  use children <- result.try(family.named(connection, caller, to))
  use siblings <- result.try(case parent {
    None -> Ok([])
    Some(id) ->
      family.named(connection, id, to)
      |> result.map(list.filter(_, fn(member) { member.session != caller }))
  })
  let up = case parent {
    Some(id) ->
      case parent_name(family, connection, id) == to {
        True -> [Address(id, to)]
        False -> []
      }
    None -> []
  }
  let candidates =
    list.map(list.append(children, siblings), fn(member) {
      Address(member.session, member.name)
    })
    |> list.append(up)
  case candidates {
    [address, ..] -> Ok(address)
    [] ->
      Error(
        "no agent named '"
        <> to
        <> "' among your children, siblings, or parent; mail sessions outside your family by id",
      )
  }
}

/// The session on another daemon, named by its ID `to`, that wrote to
/// `caller`. The daemon owns mail storage, so it supplies this lookup.
pub type Correspondents =
  fn(String, String) -> Result(Option(identity.Stub), String)

/// Resolve a local address, then the caller's relatives and correspondents on
/// other daemons: a stub a move left (`family_remote`) or a session that wrote
/// from there, which `correspondents` finds. Return the local address or the
/// destination daemon identity and host. Gated under `Sessions`, as
/// `resolve` is.
pub fn locate(
  db: storage.Storage,
  caller: String,
  to: String,
  correspondents: Correspondents,
) -> Result(identity.Destination, String) {
  use _ <- result.try(storage.permit(db, module, "locate"))
  case resolved(db, caller, to) {
    Ok(address) -> Ok(Here(address))
    Error(reason) ->
      case remote_stub(db, caller, to, correspondents) {
        Ok(Some(stub)) ->
          Ok(There(Address(stub.member, stub.name), stub.peer, stub.host))
        _ -> Error(reason)
      }
  }
}

/// Look up a remote relative by "parent" or a stub's name or ID, then a
/// correspondent by the ID of a session that wrote to `caller`. Return `None`
/// when no matching remote address is recorded. Gated under `Sessions`, as
/// `resolve` is.
pub fn remote(
  db: storage.Storage,
  caller: String,
  to: String,
  correspondents: Correspondents,
) -> Result(Option(identity.Stub), String) {
  use _ <- result.try(storage.permit(db, module, "remote"))
  remote_stub(db, caller, to, correspondents)
}

fn remote_stub(
  db: storage.Storage,
  caller: String,
  to: String,
  correspondents: Correspondents,
) -> Result(Option(identity.Stub), String) {
  storage.reading(db, rows(db).remote(_, caller, to))
  |> result.try(fn(found) {
    case found {
      Some(relative) -> Ok(Some(relative))
      None -> correspondents(caller, to)
    }
  })
}

/// Return the family display name, or a root session's name or title.
/// This is display metadata, not a stable identifier.
pub fn name_of(db: storage.Storage, session: String) -> String {
  let family = rows(db)
  storage.snapshot(db, parent_name(family, _, session))
}

/// A parent's name as its children say it: its own family name, or when it
/// is a root the name it was given or its title.
fn parent_name(
  family: core_tables.Family,
  connection: sqlight.Connection,
  id: String,
) -> String {
  case family.address(connection, id) {
    Ok(Some(address)) -> address.name
    _ -> "parent"
  }
}
