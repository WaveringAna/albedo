INSERT INTO transcript(session,payload,raw_bytes,timestamp,provider,thought_ms,row_class,turn_id,progress_call_id,tool_title,tool_failed,phase,produced_by,row_kind,stamped,calls_indexed,summary_indexed)
VALUES(@session,@payload,@raw_bytes,@timestamp,@provider,@thought_ms,@row_class,@turn_id,@progress_call_id,@tool_title,@tool_failed,@phase,@produced_by,@row_kind,1,1,1)
RETURNING seq;
