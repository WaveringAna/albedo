-- returns: StoredCommandRow
SELECT id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery FROM shell_commands
WHERE session=@session AND history_seq>=@first AND history_seq<=@last;
