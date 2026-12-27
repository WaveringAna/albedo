-- albedo: binds target_seq:INTEGER, source_seq:INTEGER, checkpoint:INTEGER
INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id)
SELECT operation_id,@branch,@target_seq,payload,timestamp,turn_id FROM continuation_markers
WHERE session=@source AND seq=@source_seq AND seq<@checkpoint ORDER BY rowid
