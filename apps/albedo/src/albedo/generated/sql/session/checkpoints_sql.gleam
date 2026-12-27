import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/session/checkpoints/sql/readiness.sql
pub type ReadinessRow {
  ReadinessRow(workspace: String, reason: String)
}

/// Generated from src/albedo/session/checkpoints/sql/readiness.sql
pub fn readiness(
  db db: sqlight.Connection,
  acknowledged acknowledged: Int,
  session session: String,
) -> Result(List(ReadinessRow), String) {
  albedo_sqlite.rows(
    "SELECT s.cwd AS workspace, CAST(CASE WHEN s.deletion_id IS NOT NULL OR s.archived = 1 THEN 'session is not open' WHEN s.stage NOT IN ('idle', 'interrupted') THEN 'session is not at rest' WHEN s.moved IS NOT NULL OR s.desired_workspace IS NOT NULL OR EXISTS (SELECT 1 FROM moves WHERE session = s.id AND state <> 'failed') THEN 'session has moved or is moving' WHEN s.acp = 1 OR s.started_by IS NOT NULL OR s.peer_closed_at IS NOT NULL OR EXISTS (SELECT 1 FROM sessions WHERE started_by = s.id) OR EXISTS (SELECT 1 FROM session_family WHERE session = s.id OR parent = s.id) OR EXISTS (SELECT 1 FROM family_remote WHERE session = s.id) OR EXISTS (SELECT 1 FROM agent_conversations WHERE session = s.id) THEN 'checkpoint requires a standalone session' WHEN EXISTS (SELECT 1 FROM mail WHERE recipient = s.id AND delivered_at IS NULL AND dropped_at IS NULL) OR EXISTS (SELECT 1 FROM mail_outbox WHERE sender = s.id AND delivered_at IS NULL AND bounced_at IS NULL) OR EXISTS (SELECT 1 FROM pending_inputs WHERE session = s.id) THEN 'session has pending deliveries' WHEN EXISTS (SELECT 1 FROM input_turns WHERE session = s.id AND state = 'running') OR EXISTS (SELECT 1 FROM operations WHERE target = s.id AND terminal_at IS NULL) OR EXISTS (SELECT 1 FROM session_side_questions WHERE session = s.id AND status = 'running') THEN 'session has unfinished work' WHEN EXISTS (SELECT 1 FROM kernel_links WHERE session = s.id) OR EXISTS (SELECT 1 FROM kernel_stages WHERE session = s.id) OR EXISTS (SELECT 1 FROM kernel_lost WHERE session = s.id) OR EXISTS (SELECT 1 FROM kernel_orphans WHERE session = s.id) OR EXISTS (SELECT 1 FROM cells WHERE session = s.id AND status = 'saved' AND started = 1) OR EXISTS (SELECT 1 FROM shell_commands WHERE session = s.id AND status = 'running') THEN 'session has a live kernel or unsettled jobs' WHEN s.stage = 'idle' AND (t.rowid IS NULL OR (t.state = 'completed' AND t.ended_at IS NOT NULL)) THEN '' WHEN @acknowledged = 1 AND t.ended_at IS NOT NULL AND ( t.state = 'interrupted' OR (t.state = 'failed' AND t.outcome_code IS NOT NULL AND t.outcome_detail IS NOT NULL) ) THEN '' ELSE 'last turn did not complete' END AS TEXT) AS reason FROM sessions s LEFT JOIN input_turns t ON t.rowid = ( SELECT rowid FROM input_turns WHERE session = s.id ORDER BY rowid DESC LIMIT 1 ) WHERE s.id = @session",
    on: db,
    with: [sqlight.int(acknowledged), sqlight.text(session)],
    expecting: {
      use workspace <- decode.field(0, decode.string)
      use reason <- decode.field(1, decode.string)
      decode.success(ReadinessRow(workspace:, reason:))
    },
  )
}
