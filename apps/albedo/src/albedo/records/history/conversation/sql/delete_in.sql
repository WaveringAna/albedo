INSERT INTO session_creation(session_id,deleted_at) VALUES(?,?) ON CONFLICT(session_id) DO UPDATE SET deleted_at=excluded.deleted_at
