-- albedo: fragment
AND COALESCE((SELECT closed_at IS NULL FROM session_family WHERE session = sessions.id), peer_closed_at IS NULL)
