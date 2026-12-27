SELECT CAST(count(*) AS INTEGER) AS count! FROM transcript WHERE instr(payload,CAST('user_image' AS BLOB))>0 OR instr(payload,CAST('tool_output' AS BLOB))>0;
