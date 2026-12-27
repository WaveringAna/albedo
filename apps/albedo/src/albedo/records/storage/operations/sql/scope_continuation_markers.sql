-- albedo: script
CREATE TABLE continuation_markers_scoped(operation_id TEXT NOT NULL,session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,payload BLOB NOT NULL,timestamp INTEGER,turn_id TEXT,UNIQUE(session,operation_id));
INSERT INTO continuation_markers_scoped(rowid,operation_id,session,seq,payload,timestamp,turn_id) SELECT rowid,operation_id,session,seq,payload,timestamp,turn_id FROM continuation_markers;
DROP TABLE continuation_markers;
ALTER TABLE continuation_markers_scoped RENAME TO continuation_markers;
CREATE INDEX continuation_markers_session ON continuation_markers(session,seq);
