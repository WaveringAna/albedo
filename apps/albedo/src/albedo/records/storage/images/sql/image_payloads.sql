SELECT payload FROM transcript
WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0;
