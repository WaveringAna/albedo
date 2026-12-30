INSERT INTO submission_events(session,seq,operation_id,payload)
SELECT @branch,m.new_seq,e.operation_id,e.payload
FROM submission_events e JOIN transcript_move_map m ON m.old_seq=e.seq
WHERE e.session=@source ORDER BY e.seq,e.rowid;
