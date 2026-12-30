INSERT INTO work_sessions(work_id,session,position)
SELECT @id, value, key+1 FROM json_each(@sessions)
