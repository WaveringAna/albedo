-- albedo: script
CREATE TABLE IF NOT EXISTS mail (
 id TEXT PRIMARY KEY,
 recipient TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 sender TEXT REFERENCES sessions(id) ON DELETE SET NULL,
 sender_name TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('task','request','message','result','unreviewed','webhook','event','chat','continue','acp','shell','note','job')),
 body TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 delivered_at INTEGER,
 delivery_owner TEXT NOT NULL DEFAULT 'mail' CHECK(delivery_owner IN ('mail','input')),
 attempts INTEGER NOT NULL DEFAULT 0,
 last_error TEXT,
 position INTEGER NOT NULL DEFAULT 0,
 display TEXT,
 payload BLOB,
 dropped_at INTEGER,
 deliver TEXT NOT NULL DEFAULT 'steer' CHECK(deliver IN ('steer','wait','alone','next_turn','attach')),
 key TEXT
);
CREATE TABLE IF NOT EXISTS mail_stops (
 letter TEXT PRIMARY KEY REFERENCES mail(id) ON DELETE CASCADE,
 reason TEXT NOT NULL,
 detail TEXT
) WITHOUT ROWID;
