-- albedo: script
CREATE TABLE IF NOT EXISTS transfers(id TEXT NOT NULL,role TEXT NOT NULL CHECK(role IN ('export','import')),intent TEXT NOT NULL,state TEXT NOT NULL,manifest TEXT NOT NULL,bytes INTEGER NOT NULL,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(id,role));
CREATE TABLE IF NOT EXISTS transfer_occurrences(kind TEXT NOT NULL CHECK(kind IN ('schedule','webhook','letter')),origin TEXT NOT NULL,key TEXT NOT NULL,transfer TEXT NOT NULL,detail TEXT,PRIMARY KEY(kind,origin,key)) WITHOUT ROWID;
