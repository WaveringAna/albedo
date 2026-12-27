SELECT CAST(EXISTS(SELECT 1 FROM sessions WHERE id=?) AS INTEGER) AS already_exists!, CAST(EXISTS(SELECT 1 FROM session_creation WHERE session_id=? AND deleted_at IS NOT NULL) AS INTEGER) AS deleted!
