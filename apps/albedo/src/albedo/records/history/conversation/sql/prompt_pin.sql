SELECT p.instructions AS instructions?, p.context AS context?, COALESCE(p.head, 0) AS head! FROM sessions s LEFT JOIN session_prompts p ON p.session=s.id AND p.kind='pinned' WHERE s.id=?
