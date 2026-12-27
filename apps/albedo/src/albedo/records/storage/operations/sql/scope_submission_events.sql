-- albedo: script
CREATE TABLE submission_events_scoped(session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,operation_id TEXT NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id));
INSERT INTO submission_events_scoped(rowid,session,seq,operation_id,payload) SELECT rowid,session,seq,operation_id,payload FROM submission_events;
DROP TABLE submission_events;
ALTER TABLE submission_events_scoped RENAME TO submission_events;
CREATE INDEX submission_events_session ON submission_events(session,seq);
