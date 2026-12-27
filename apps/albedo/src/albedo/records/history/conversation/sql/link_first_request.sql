-- albedo: binds request:INTEGER, turn:TEXT?
UPDATE transcript SET first_sent_by=@request WHERE session=@session AND seq>(SELECT since FROM transcript_links)
AND first_sent_by IS NULL AND produced_by IS NOT CAST(@request AS INTEGER) AND (seq IN (SELECT value FROM json_each(@positions)) OR turn_id=@turn)
