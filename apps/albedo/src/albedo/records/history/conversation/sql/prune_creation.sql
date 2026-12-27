-- albedo: binds limit:INTEGER
DELETE FROM session_creation WHERE session_id IN (SELECT session_id FROM session_creation WHERE deleted_at IS NOT NULL AND deleted_at<? ORDER BY deleted_at LIMIT @limit)
