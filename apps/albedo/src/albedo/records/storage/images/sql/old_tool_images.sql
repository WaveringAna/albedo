-- returns: ImagePayloadRow
SELECT seq,payload FROM transcript WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0 AND instr(payload,CAST('tool_output' AS BLOB))>0 AND timestamp<@cutoff;
