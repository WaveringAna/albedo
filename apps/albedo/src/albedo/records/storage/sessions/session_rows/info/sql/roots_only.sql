-- albedo: fragment
AND NOT EXISTS (SELECT 1 FROM session_family WHERE session = sessions.id)
