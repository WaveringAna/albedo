-- albedo: fragment
AND s.id IN (SELECT session FROM session_family WHERE parent=? UNION ALL SELECT id FROM sessions WHERE started_by=?)
