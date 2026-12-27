-- albedo: binds until:INTEGER, session:TEXT
UPDATE sessions SET prompt_warm_until=@until WHERE id=@session AND (prompt_warm_until IS NULL OR prompt_warm_until<@until)
