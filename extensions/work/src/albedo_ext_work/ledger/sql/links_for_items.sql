SELECT work_id, session FROM work_sessions
WHERE work_id IN (SELECT value FROM json_each(@ids))
ORDER BY work_id, position
