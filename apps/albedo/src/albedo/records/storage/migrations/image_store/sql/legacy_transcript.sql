SELECT seq,payload FROM transcript
WHERE seq>@after AND (instr(payload,CAST('user_image' AS BLOB))>0 OR instr(payload,CAST('tool_output' AS BLOB))>0) ORDER BY seq LIMIT @limit;
