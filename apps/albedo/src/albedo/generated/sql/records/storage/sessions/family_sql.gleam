import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import albedo_sqlite/template
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/family/sql/children.sql
///   src/albedo/records/storage/sessions/family/sql/member.sql
///   src/albedo/records/storage/sessions/family/sql/named_child.sql
pub type FamilyMemberRow {
  FamilyMemberRow(
    session: String,
    parent: String,
    name: String,
    depth: Int,
    closed: Int,
  )
}

fn family_member_row_decoder() -> decode.Decoder(FamilyMemberRow) {
  use session <- decode.field(0, decode.string)
  use parent <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use depth <- decode.field(3, decode.int)
  use closed <- decode.field(4, decode.int)
  decode.success(FamilyMemberRow(session:, parent:, name:, depth:, closed:))
}

/// Generated from src/albedo/records/storage/sessions/family/sql/abort_handoff.sql
pub fn abort_handoff(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE session_family SET handoff_pending = 0 WHERE session = @session AND handoff_pending = 1 RETURNING session AS session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/add_session_family_verifier.sql
pub fn add_session_family_verifier(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/sessions/family/sql/add_session_family_verifier.sql",
      #("session_family", [
        #(
          "verifier",
          "ALTER TABLE session_family ADD COLUMN verifier TEXT NOT NULL DEFAULT '';",
        ),
        #(
          "handoff_pending",
          "ALTER TABLE session_family ADD COLUMN handoff_pending INTEGER NOT NULL DEFAULT 0 CHECK(handoff_pending IN (0,1));",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/sessions/family/sql/address.sql
pub type AddressRow {
  AddressRow(id: String, name: String)
}

/// Generated from src/albedo/records/storage/sessions/family/sql/address.sql
pub fn address(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(AddressRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(f.name,NULLIF(s.name,''),s.title) AS name FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use name <- decode.field(1, decode.string)
      decode.success(AddressRow(id:, name:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/capture_in.sql
pub fn capture_in(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT family_revision FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/changed_in.sql
pub fn changed_in(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET family_revision=family_revision+1 WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/children.sql
pub fn children(
  db db: sqlight.Connection,
  parent parent: String,
) -> Result(List(FamilyMemberRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,parent AS parent,name,depth,CAST(closed_at IS NOT NULL AS INTEGER) AS closed FROM session_family WHERE parent=@parent ORDER BY created_at",
    on: db,
    with: [sqlight.text(parent)],
    expecting: family_member_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/claim_deletion.sql
pub fn claim_deletion(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT config_revision FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/claim_unused_acp.sql
pub fn claim_unused_acp(
  db db: sqlight.Connection,
  deletion_id deletion_id: Option(String),
  id id: String,
  created_at created_at: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE sessions SET deletion_id=@deletion_id WHERE id IN ( SELECT id FROM unused_acp_candidates WHERE id=@id AND created_at<=@created_at ) RETURNING id AS id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, deletion_id),
      sqlight.text(id),
      sqlight.int(created_at),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/close.sql
pub fn close(
  db db: sqlight.Connection,
  closed_at closed_at: Option(Int),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_family SET closed_at=? WHERE session=?",
    on: db,
    with: [sqlight.nullable(sqlight.int, closed_at), sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/close_peer.sql
pub fn close_peer(
  db db: sqlight.Connection,
  peer_closed_at peer_closed_at: Option(Int),
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE sessions SET peer_closed_at=? WHERE id=? AND started_by IS NOT NULL AND peer_closed_at IS NULL RETURNING id AS id",
    on: db,
    with: [sqlight.nullable(sqlight.int, peer_closed_at), sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/correspondent.sql
pub type CorrespondentRow {
  CorrespondentRow(
    sender: String,
    sender_name: String,
    peer: String,
    host: String,
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/correspondent.sql
pub fn correspondent(
  db db: sqlight.Connection,
  recipient recipient: String,
  sender sender: String,
) -> Result(List(CorrespondentRow), String) {
  albedo_sqlite.rows(
    "SELECT r.sender AS sender,m.sender_name,r.peer,r.host FROM mail m JOIN mail_remote r ON r.letter=m.id WHERE m.recipient=@recipient AND r.sender=@sender LIMIT 1",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(sender)],
    expecting: {
      use sender <- decode.field(0, decode.string)
      use sender_name <- decode.field(1, decode.string)
      use peer <- decode.field(2, decode.string)
      use host <- decode.field(3, decode.string)
      decode.success(CorrespondentRow(sender:, sender_name:, peer:, host:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/count_children.sql
pub fn count_children(
  db db: sqlight.Connection,
  parent parent: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) FROM session_family WHERE parent=?",
    on: db,
    with: [sqlight.text(parent)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/create_family_tables.sql
pub fn create_family_tables(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/sessions/family/sql/create_family_tables.sql",
      "CREATE TABLE IF NOT EXISTS session_family (\n session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n parent TEXT NOT NULL REFERENCES sessions(id),\n name TEXT NOT NULL,\n depth INTEGER NOT NULL CHECK(depth >= 1),\n created_at INTEGER NOT NULL,\n closed_at INTEGER,\n UNIQUE(parent,name)\n);\nCREATE INDEX IF NOT EXISTS session_family_parent ON session_family(parent);\nCREATE TABLE IF NOT EXISTS family_remote (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n member TEXT NOT NULL,\n relation TEXT NOT NULL CHECK(relation IN ('parent','child','sibling')),\n name TEXT NOT NULL,\n peer TEXT NOT NULL,\n host TEXT NOT NULL,\n PRIMARY KEY(session,member)\n) WITHOUT ROWID;\nCREATE VIEW IF NOT EXISTS unused_acp_candidates AS\nSELECT id, created_at FROM sessions\nWHERE acp=1 AND input_order=0\n  AND NOT EXISTS (SELECT 1 FROM transcript WHERE session=sessions.id)\n  AND deletion_id IS NULL\n  AND NOT EXISTS (SELECT 1 FROM session_family WHERE parent=sessions.id);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/delete_session_session_family.sql
pub fn delete_session_session_family(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_family WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/deletion_cursor.sql
pub const deletion_cursor =
  "AND (COALESCE(f.depth,0)<? OR (COALESCE(f.depth,0)=? AND s.id>?))"

/// Generated from src/albedo/records/storage/sessions/family/sql/deletion_members_marked.sql
pub fn deletion_members_marked(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(changes() AS INTEGER) AS members",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/deletion_page.sql
pub type DeletionPageRow {
  DeletionPageRow(id: String, depth: Int)
}

/// Generated from src/albedo/records/storage/sessions/family/sql/deletion_page.sql
pub fn deletion_page(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  token token: String,
) -> Result(List(DeletionPageRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id, COALESCE(f.depth,0) AS depth FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " AND s.deletion_id=@token ORDER BY depth DESC,s.id LIMIT 200",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.text(token)]),
    expecting: {
      use id <- decode.field(0, decode.string)
      use depth <- decode.field(1, decode.int)
      decode.success(DeletionPageRow(id:, depth:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/finish_handoff.sql
pub fn finish_handoff(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE session_family SET handoff_pending = 0 WHERE session = @session AND handoff_pending = 1 AND closed_at IS NULL RETURNING session AS session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/handoff_pending.sql
pub fn handoff_pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT session AS session FROM session_family WHERE session = @session AND handoff_pending = 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/has_running_turn.sql
pub fn has_running_turn(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT EXISTS(SELECT 1 FROM input_turns WHERE session=? AND state='running')",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/insert_member.sql
pub fn insert_member(
  db db: sqlight.Connection,
  session session: Option(String),
  parent parent: String,
  name name: String,
  depth depth: Int,
  created_at created_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,?,?,?,?)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.text(parent),
      sqlight.text(name),
      sqlight.int(depth),
      sqlight.int(created_at),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/link_in.sql
pub type LinkInRow {
  LinkInRow(open: Int, taken: Int)
}

/// Generated from src/albedo/records/storage/sessions/family/sql/link_in.sql
pub fn link_in(
  db db: sqlight.Connection,
  name name: String,
  parent parent: String,
) -> Result(List(LinkInRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COALESCE(SUM(closed_at IS NULL),0) AS INTEGER) AS open, CAST(COALESCE(SUM(name=@name),0) AS INTEGER) AS taken FROM session_family WHERE parent=@parent",
    on: db,
    with: [sqlight.text(name), sqlight.text(parent)],
    expecting: {
      use open <- decode.field(0, decode.int)
      use taken <- decode.field(1, decode.int)
      decode.success(LinkInRow(open:, taken:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/mark_deletion.sql
pub fn mark_deletion(
  db db: sqlight.Connection,
  root root: String,
  subtree subtree: Int,
  token token: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "WITH RECURSIVE captured(id) AS ( SELECT @root UNION SELECT f.session FROM session_family f JOIN captured c ON f.parent=c.id WHERE @subtree=1 ), unclaimed(allowed) AS MATERIALIZED ( SELECT NOT EXISTS ( SELECT 1 FROM sessions locked WHERE locked.id IN (SELECT id FROM captured) AND locked.deletion_id IS NOT NULL ) ) UPDATE sessions SET deletion_id=@token WHERE id IN (SELECT id FROM captured) AND (SELECT allowed FROM unclaimed)",
    on: db,
    with: [sqlight.text(root), sqlight.int(subtree), sqlight.text(token)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/member.sql
pub fn member(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(FamilyMemberRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,parent AS parent,name,depth,CAST(closed_at IS NOT NULL AS INTEGER) AS closed FROM session_family WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: family_member_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/named_child.sql
pub fn named_child(
  db db: sqlight.Connection,
  parent parent: String,
  name name: String,
) -> Result(List(FamilyMemberRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,parent AS parent,name,depth,CAST(closed_at IS NOT NULL AS INTEGER) AS closed FROM session_family WHERE parent=@parent AND name=@name",
    on: db,
    with: [sqlight.text(parent), sqlight.text(name)],
    expecting: family_member_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/peer_is_closed.sql
pub fn peer_is_closed(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(peer_closed_at IS NOT NULL AS INTEGER) AS closed FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/pending_handoffs.sql
pub fn pending_handoffs(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT session AS session FROM session_family WHERE handoff_pending = 1",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/record_stubs.sql
pub fn record_stubs(
  db db: sqlight.Connection,
  session session: String,
  member member: String,
  relation relation: String,
  name name: String,
  peer peer: String,
  host host: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO family_remote(session,member,relation,name,peer,host) VALUES(?,?,?,?,?,?) ON CONFLICT(session,member) DO UPDATE SET relation=excluded.relation,name=excluded.name,peer=excluded.peer,host=excluded.host",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(member),
      sqlight.text(relation),
      sqlight.text(name),
      sqlight.text(peer),
      sqlight.text(host),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/release_deletion.sql
pub fn release_deletion(
  db db: sqlight.Connection,
  deletion_id deletion_id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET deletion_id=NULL WHERE deletion_id=?",
    on: db,
    with: [sqlight.text(deletion_id)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/remote.sql
pub type RemoteRow {
  RemoteRow(
    member: String,
    relation: String,
    name: String,
    peer: String,
    host: String,
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/remote.sql
pub fn remote(
  db db: sqlight.Connection,
  session session: String,
  member member: String,
) -> Result(List(RemoteRow), String) {
  albedo_sqlite.rows(
    "SELECT member,relation,name,peer,host FROM family_remote WHERE session=?1 AND (member=?2 OR (?2='parent' AND relation='parent') OR name=?2) LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.text(member)],
    expecting: {
      use member <- decode.field(0, decode.string)
      use relation <- decode.field(1, decode.string)
      use name <- decode.field(2, decode.string)
      use peer <- decode.field(3, decode.string)
      use host <- decode.field(4, decode.string)
      decode.success(RemoteRow(member:, relation:, name:, peer:, host:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/reserve_handoff.sql
pub fn reserve_handoff(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_family SET handoff_pending = 1 WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/role.sql
pub fn role(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT role FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/root_in.sql
pub fn root_in(
  db db: sqlight.Connection,
  param param: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "WITH RECURSIVE lineage(id) AS (SELECT ? UNION SELECT f.parent FROM session_family f JOIN lineage l ON f.session=l.id) SELECT id AS id FROM lineage WHERE NOT EXISTS (SELECT 1 FROM session_family f WHERE f.session=lineage.id) LIMIT 1",
    on: db,
    with: [sqlight.text(param)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/set_role.sql
pub fn set_role(
  db db: sqlight.Connection,
  role role: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("UPDATE sessions SET role=? WHERE id=?", on: db, with: [
    sqlight.text(role),
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/records/storage/sessions/family/sql/set_verifier.sql
pub fn set_verifier(
  db db: sqlight.Connection,
  verifier verifier: String,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_family SET verifier=? WHERE session=?",
    on: db,
    with: [sqlight.text(verifier), sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/started_by.sql
pub fn started_by(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT started_by FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/unused_acp_sessions.sql
pub fn unused_acp_sessions(
  db db: sqlight.Connection,
  created_at created_at: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM unused_acp_candidates WHERE created_at<=@created_at",
    on: db,
    with: [sqlight.int(created_at)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/family/sql/verifier.sql
pub type VerifierRow {
  VerifierRow(coalesce: String, verifier: String)
}

/// Generated from src/albedo/records/storage/sessions/family/sql/verifier.sql
pub fn verifier(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(VerifierRow), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(s.desired_workspace,s.cwd),f.verifier FROM session_family f JOIN sessions s ON s.id=f.session WHERE f.session=? AND f.verifier<>''",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use coalesce <- decode.field(0, decode.string)
      use verifier <- decode.field(1, decode.string)
      decode.success(VerifierRow(coalesce:, verifier:))
    },
  )
}
