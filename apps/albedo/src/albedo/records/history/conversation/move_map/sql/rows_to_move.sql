-- albedo: columns seq:INTEGER, payload:BLOB, raw_bytes:INTEGER?, timestamp:INTEGER?, provider:TEXT?, thought_ms:INTEGER?, row_class:TEXT?, turn_id:TEXT?, calls_indexed:INTEGER, summary_indexed:INTEGER, phase:TEXT?, stamped:INTEGER, row_kind:TEXT?
SELECT seq,CAST(body AS BLOB) AS payload!,raw_bytes,timestamp,provider,thought_ms,row_class,turn_id,calls_indexed,summary_indexed,phase,stamped,row_kind
FROM transcript_contents WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)
