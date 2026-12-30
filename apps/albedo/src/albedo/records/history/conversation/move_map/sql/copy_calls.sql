INSERT INTO transcript_calls(session,call_id,seq,name,call_index,arguments_bytes)
SELECT @branch,c.call_id,m.new_seq,c.name,c.call_index,c.arguments_bytes
FROM transcript_calls c JOIN transcript_move_map m ON m.old_seq=c.seq
WHERE c.session=@source;
