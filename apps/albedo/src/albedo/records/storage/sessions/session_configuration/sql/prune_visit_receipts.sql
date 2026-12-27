DELETE FROM session_visits WHERE id IN (SELECT id FROM session_visits WHERE created_at<? ORDER BY created_at LIMIT 128)
