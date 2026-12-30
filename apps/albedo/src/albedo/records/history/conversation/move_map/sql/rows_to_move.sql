SELECT seq,payload,raw_bytes,timestamp,provider,thought_ms,row_class,turn_id,calls_indexed,summary_indexed,phase,stamped,row_kind
FROM transcript WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)
