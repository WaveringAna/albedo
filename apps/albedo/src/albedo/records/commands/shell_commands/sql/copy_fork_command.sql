INSERT INTO shell_commands(
  session,id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery
)
SELECT CAST(@branch AS TEXT),id,command,status,exit_code,output,output_bytes,truncated,error,
       CAST(@new_position AS INTEGER),delivery
FROM shell_commands
WHERE session=CAST(@source AS TEXT) AND history_seq=CAST(@old_position AS INTEGER);
