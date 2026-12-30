//// The daemon's side of session families: the `session_family` and
//// `family_remote` tables and their schema, admission and limits for new
//// children, closing, the revision a family change bumps, remote stubs, and
//// deletion claims. The reads and writes extensions use run here too
//// (`operations`); `sdk/family` checks a caller's capabilities before it
//// calls them and resolves addresses over them.

import albedo/generated/sql/records/storage/sessions/family_sql
import albedo/generated/sql/records/storage/sessions/session_rows_sql
import albedo_clock
import albedo_sdk/core_tables
import albedo_sdk/family as families
import albedo_sdk/session_identity.{
  type Address, type Stub, Address, Member, Stub,
} as identity
import albedo_sqlite

import albedo/platform/mesh/fence
import albedo/platform/refusal.{type Refusal}
import albedo/platform/settings/family_limits
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo_sdk/settings
import albedo_sdk/store
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Member =
  identity.Member

pub type Facts {
  Facts(
    root_id: String,
    member: Option(Member),
    revision: Int,
    role: String,
    started_by: Option(String),
    closed: Bool,
  )
}

/// Create or upgrade the family tables. Used during installation, not for
/// each family lookup. Storage failures propagate.
pub fn initialise(db: store.Store) -> Result(Nil, String) {
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      use _ <- result.try(family_sql.create_family_tables(db: connection))
      family_sql.add_session_family_verifier(db: connection)
      |> result.replace(Nil)
    })
  })
}

/// The reads and writes `core_store.tables` gathers for `sdk/family`.
pub fn operations() -> core_tables.Family {
  core_tables.Family(
    member: member_in,
    children:,
    named:,
    address:,
    remote:,
    started_by:,
    role:,
    set_role:,
    verifier:,
    set_verifier:,
    peer_closed:,
  )
}

fn member_from_row(row: family_sql.FamilyMemberRow) -> Member {
  Member(row.session, row.parent, row.name, row.depth, row.closed != 0)
}

/// A child's family membership on the caller's connection, or `None` for a
/// root.
fn member_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(Member), String) {
  family_sql.member(db: connection, session: session)
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.map(member_from_row)
  })
}

fn children(
  connection: sqlight.Connection,
  parent: String,
) -> Result(List(Member), String) {
  family_sql.children(db: connection, parent: parent)
  |> result.map(list.map(_, member_from_row))
}

fn named(
  connection: sqlight.Connection,
  parent: String,
  name: String,
) -> Result(List(Member), String) {
  family_sql.named_child(db: connection, parent: parent, name: name)
  |> result.map(list.map(_, member_from_row))
}

fn address(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(Address), String) {
  family_sql.address(db: connection, id: session)
  |> result.map(
    list.map(_, fn(row) {
      let id = row.id
      let name = row.name
      Address(id, name)
    }),
  )
  |> albedo_sqlite.optional_first
}

fn remote(
  connection: sqlight.Connection,
  caller: String,
  to: String,
) -> Result(Option(Stub), String) {
  family_sql.remote(db: connection, session: caller, member: to)
  |> result.map(
    list.map(_, fn(row) {
      let member = row.member
      let relation = row.relation
      let name = row.name
      let peer = row.peer
      let host = row.host
      Stub(member, relation, name, peer, host)
    }),
  )
  |> albedo_sqlite.optional_first
}

fn started_by(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  family_sql.started_by(db: connection, id: session)
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

fn role(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  family_sql.role(db: connection, id: session)
  |> albedo_sqlite.optional_first
}

fn set_role(
  connection: sqlight.Connection,
  session: String,
  value: String,
) -> Result(Nil, String) {
  family_sql.set_role(db: connection, role: value, id: session)
}

fn verifier(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(#(String, String)), String) {
  family_sql.verifier(db: connection, session: session)
  |> result.map(
    list.map(_, fn(row) {
      let cwd = row.coalesce
      let command = row.verifier
      #(cwd, command)
    }),
  )
  |> albedo_sqlite.optional_first
}

fn set_verifier(
  connection: sqlight.Connection,
  session: String,
  command: String,
) -> Result(Nil, String) {
  family_sql.set_verifier(db: connection, verifier: command, session: session)
}

fn peer_closed(
  connection: sqlight.Connection,
  session: String,
) -> Result(Bool, String) {
  family_sql.peer_is_closed(db: connection, id: session)
  |> albedo_sqlite.first(missing: "session not found")
  |> result.map(fn(value) { value == 1 })
}

/// The `families.Correspondents` lookup over this daemon's mail: a session on
/// another daemon, named by its ID, that wrote to the caller.
pub fn correspondents(db: store.Store) -> families.Correspondents {
  fn(caller, to) {
    store.reading(db, fn(connection) {
      family_sql.correspondent(db: connection, recipient: caller, sender: to)
      |> result.map(
        list.map(_, fn(row) {
          Stub(row.sender, "", row.sender_name, row.peer, row.host)
        }),
      )
    })
    |> albedo_sqlite.optional_first
  }
}

/// Family identity and its membership validator share the caller's store read.
pub fn capture_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Facts, String) {
  use root <- result.try(root_in(connection, session))
  use revision <- result.try(
    family_sql.capture_in(db: connection, id: root)
    |> albedo_sqlite.first(missing: "family root not found"),
  )
  use member <- result.try(member_in(connection, session))
  let role =
    role(connection, session)
    |> result.unwrap(None)
    |> option.unwrap("")
  let started_by = started_by(connection, session) |> result.unwrap(None)
  let closed = peer_closed(connection, session) |> result.unwrap(False)
  Ok(Facts(root, member, revision, role, started_by, closed))
}

/// The ancestor with no parent of its own. Every row links a new session
/// under one that already exists, so lineages have no cycles; `UNION` stops
/// the walk on a repeated id even so.
fn root_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(String, String) {
  family_sql.root_in(db: connection, param: session)
  |> albedo_sqlite.first(missing: "family root not found")
}

/// Called before removing members, while their ancestor links still exist.
pub fn changed_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use root <- result.try(root_in(connection, session))
  family_sql.changed_in(db: connection, id: root)
}

/// The caller owns the transaction that also creates the child and its task.
pub fn link_in(
  connection: sqlight.Connection,
  child: String,
  parent: String,
  name: String,
  limits: family_limits.Limits,
) -> Result(Member, Refusal) {
  use _ <- result.try(fence.local(settings.home(), parent))
  use _ <- result.try(open_in(connection, parent))
  use _ <- result.try(
    families.valid_name(name)
    |> result.map_error(fn(failure) {
      refusal.ChildAddressInvalid(families.name_text(failure))
    }),
  )
  use above <- result.try(refusal.storage(member_in(connection, parent)))
  let depth = case above {
    Some(member) -> member.depth + 1
    None -> 1
  }
  use #(open, taken) <- result.try(
    family_sql.link_in(db: connection, name:, parent:)
    |> result.map(
      list.map(_, fn(row) {
        let open = row.open
        let taken = row.taken
        #(open, taken > 0)
      }),
    )
    |> albedo_sqlite.first(missing: "no sibling count")
    |> refusal.storage,
  )
  use _ <- result.try(case limits.depth {
    settings.Limited(deepest) if depth > deepest ->
      Error(refusal.DepthLimit(deepest))
    _ -> Ok(Nil)
  })
  use _ <- result.try(case limits.children {
    settings.Limited(most) if open >= most -> Error(refusal.ChildrenLimit(most))
    _ -> Ok(Nil)
  })
  use _ <- result.try(case taken {
    True -> Error(refusal.ChildAddressTaken(name))
    False -> Ok(Nil)
  })
  use _ <- result.try(
    family_sql.insert_member(
      db: connection,
      session: Some(child),
      parent: parent,
      name: name,
      depth: depth,
      created_at: albedo_clock.system_ms(),
    )
    |> refusal.storage,
  )
  changed_in(connection, parent)
  |> result.replace(Member(child, parent, name, depth, False))
  |> refusal.storage
}

pub fn close(db: store.Store, session: String) -> Result(Nil, String) {
  store.query(db, fn(connection) {
    use _ <- result.try(
      fence.local(settings.home(), session) |> result.map_error(refusal.explain),
    )
    store.transaction(connection, fn() { close_in(connection, session) })
  })
}

pub fn close_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use found <- result.try(member_in(connection, session))
  case found {
    Some(Member(closed: False, ..)) -> {
      use _ <- result.try(family_sql.close(
        db: connection,
        closed_at: Some(albedo_clock.system_ms()),
        session: session,
      ))
      use _ <- result.try(mail.bounce_closed_in(connection, session))
      changed_in(connection, session)
    }
    None -> {
      use closed <- result.try(family_sql.close_peer(
        db: connection,
        peer_closed_at: Some(albedo_clock.system_ms()),
        id: session,
      ))
      case closed {
        [_] -> {
          use _ <- result.try(mail.bounce_closed_in(connection, session))
          changed_in(connection, session)
        }
        _ -> Ok(Nil)
      }
    }
    _ -> Ok(Nil)
  }
}

/// A deletion claim blocks child and execution admission for its captured rows.
pub type DeletionRequest {
  DeletionRequest(
    session: String,
    configuration_revision: Int,
    family_revision: Int,
    subtree: Bool,
  )
}

pub type DeletionClaim {
  DeletionClaim(token: String, session: String, captured_count: Int)
}

pub type DeletionMember =
  family_sql.DeletionPageRow

/// Whether a session can take a change right now.
pub type Availability {
  Open
  Missing
  /// A deletion has claimed it.
  Claimed
}

pub fn availability(
  db: sqlight.Connection,
  session: String,
) -> Result(Availability, String) {
  use rows <- result.map(session_rows_sql.availability(db:, session:))
  case rows {
    [] -> Missing
    [1, ..] -> Open
    [_, ..] -> Claimed
  }
}

/// `availability` as the refusal a change to the session gets when it is not
/// open.
pub fn open_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, Refusal) {
  case refusal.storage(availability(db, session)) {
    Ok(Open) -> Ok(Nil)
    Ok(Missing) -> Error(refusal.SessionNotFound)
    Ok(Claimed) -> Error(refusal.DeletionInProgress)
    Error(error) -> Error(error)
  }
}

pub fn claim_deletion(
  ledger: store.Store,
  request: DeletionRequest,
  token: String,
  deadline: Int,
) -> Result(DeletionClaim, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(case albedo_clock.monotonic_ms() >= deadline {
        True ->
          Error(refusal.Unavailable("deletion admission deadline reached"))
        False -> Ok(Nil)
      })
      use _ <- result.try(fence.local(settings.home(), request.session))
      use revisions <- result.try(
        family_sql.claim_deletion(db: db, id: request.session)
        |> refusal.storage,
      )
      use revision <- result.try(case revisions {
        [revision, ..] -> Ok(revision)
        [] -> Error(refusal.SessionNotFound)
      })
      use facts <- result.try(refusal.storage(capture_in(db, request.session)))
      use _ <- result.try(
        case
          revision == request.configuration_revision
          && facts.revision == request.family_revision
        {
          True -> Ok(Nil)
          False -> Error(refusal.ConfigurationChanged)
        },
      )
      let scope = case request.subtree {
        True -> 1
        False -> 0
      }
      use _ <- result.try(check_leaf_deletable(db, request))
      use _ <- result.try(
        family_sql.mark_deletion(
          db: db,
          token:,
          root: request.session,
          subtree: scope,
        )
        |> refusal.storage,
      )
      // Read changes() on this connection before any other write.
      use members <- result.try(
        family_sql.deletion_members_marked(db:)
        |> albedo_sqlite.first(missing: "family unavailable")
        |> refusal.storage,
      )
      use _ <- result.try(case members {
        0 -> Error(refusal.DeletionInProgress)
        _ -> Ok(Nil)
      })
      use _ <- result.try(
        operations.cancel_deletion_in(db, token) |> refusal.storage,
      )
      Ok(DeletionClaim(token, request.session, members))
    })
  })
}

fn check_leaf_deletable(
  db: sqlight.Connection,
  request: DeletionRequest,
) -> Result(Nil, Refusal) {
  use leaf_children <- result.try(
    family_sql.count_children(db: db, parent: request.session)
    |> albedo_sqlite.first(missing: "family unavailable")
    |> refusal.storage,
  )
  use _ <- result.try(case !request.subtree && leaf_children > 0 {
    True -> Error(refusal.SessionHasChildren)
    False -> Ok(Nil)
  })
  use active <- result.try(
    family_sql.has_running_turn(db: db, session: request.session)
    |> albedo_sqlite.first(missing: "session activity unavailable")
    |> refusal.storage,
  )
  case !request.subtree && active == 1 {
    True -> Error(refusal.Busy("session must be idle to delete"))
    False -> Ok(Nil)
  }
}

// An accepted input increments input_order before execution or transcript writes.
pub fn unused_acp_sessions(
  ledger: store.Store,
  cutoff: Int,
) -> Result(List(String), String) {
  store.reading(ledger, family_sql.unused_acp_sessions(
    db: _,
    created_at: cutoff,
  ))
}

pub fn claim_unused_acp(
  ledger: store.Store,
  session: String,
  cutoff: Int,
  token: String,
) -> Result(Option(DeletionClaim), String) {
  store.query(ledger, fn(db) {
    use claimed <- result.try(family_sql.claim_unused_acp(
      db: db,
      deletion_id: Some(token),
      id: session,
      created_at: cutoff,
    ))
    Ok(case claimed {
      [_] -> Some(DeletionClaim(token, session, 1))
      _ -> None
    })
  })
}

/// Keyset pages retain deepest-first order even as earlier rows disappear.
pub fn deletion_members(
  ledger: store.Store,
  claim: DeletionClaim,
  after_member: Option(DeletionMember),
) -> Result(List(DeletionMember), String) {
  let predicates = case after_member {
    None -> []
    Some(member) -> [
      #(family_sql.deletion_cursor, [
        sqlight.int(member.depth),
        sqlight.int(member.depth),
        sqlight.text(member.id),
      ]),
    ]
  }
  store.reading(ledger, family_sql.deletion_page(
    db: _,
    predicates:,
    token: claim.token,
  ))
}

pub fn release_deletion(
  ledger: store.Store,
  claim: DeletionClaim,
) -> Result(Nil, String) {
  store.writing(ledger, family_sql.release_deletion(
    db: _,
    deletion_id: claim.token,
  ))
}
