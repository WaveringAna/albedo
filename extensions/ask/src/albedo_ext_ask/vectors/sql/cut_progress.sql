-- albedo: binds seq:INTEGER
UPDATE ask_sessions SET low=min(low, @seq), high=min(high, @seq)
WHERE session=@session
