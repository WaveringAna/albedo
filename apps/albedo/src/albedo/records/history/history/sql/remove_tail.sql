-- albedo: binds cells:TEXT
DELETE FROM transcript_traces WHERE session=@session AND cell_id IN (SELECT value FROM json_each(@cells));
