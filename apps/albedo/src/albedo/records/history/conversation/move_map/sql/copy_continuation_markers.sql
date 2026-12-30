-- albedo: binds checkpoint:INTEGER
INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id)
SELECT c.operation_id,@branch,m.new_seq,c.payload,c.timestamp,c.turn_id
FROM continuation_markers c JOIN transcript_move_map m ON m.old_seq=c.seq
WHERE c.session=@source AND c.seq<@checkpoint ORDER BY c.seq,c.rowid;
