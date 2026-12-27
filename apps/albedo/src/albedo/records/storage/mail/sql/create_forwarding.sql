-- albedo: script
CREATE TABLE IF NOT EXISTS mail_outbox (
 id TEXT PRIMARY KEY,
 recipient TEXT NOT NULL,
 sender TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 sender_name TEXT NOT NULL,
 kind TEXT NOT NULL,
 body TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 peer TEXT NOT NULL,
 host TEXT NOT NULL,
 direction TEXT NOT NULL CHECK(direction IN ('push','pull')),
 delivered_at INTEGER,
 bounced_at INTEGER,
 last_error TEXT
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS mail_outbox_waiting ON mail_outbox(direction,peer,created_at) WHERE delivered_at IS NULL AND bounced_at IS NULL;
CREATE INDEX IF NOT EXISTS mail_outbox_sender ON mail_outbox(sender,recipient,created_at);
CREATE TABLE IF NOT EXISTS mail_peers (
 peer TEXT PRIMARY KEY,
 host TEXT NOT NULL,
 unreachable_since INTEGER,
 last_error TEXT,
 collected_at INTEGER
) WITHOUT ROWID;
