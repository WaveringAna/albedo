-- albedo: binds target_seq:INTEGER, source_seq:INTEGER
INSERT INTO submission_events(session,seq,operation_id,payload)
SELECT @branch,@target_seq,operation_id,payload FROM submission_events
WHERE session=@source AND seq=@source_seq ORDER BY rowid
