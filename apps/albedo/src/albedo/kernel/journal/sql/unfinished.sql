SELECT id AS id!, source, source_frame FROM cells
WHERE session = @session AND status = 'saved' AND started = 1
ORDER BY rowid DESC
