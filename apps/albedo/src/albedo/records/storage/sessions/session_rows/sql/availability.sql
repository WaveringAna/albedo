SELECT CAST(deletion_id IS NULL AS INTEGER) AS available!
FROM sessions WHERE id = @session;
