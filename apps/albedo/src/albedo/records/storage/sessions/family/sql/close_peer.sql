UPDATE sessions SET peer_closed_at=? WHERE id=? AND started_by IS NOT NULL AND peer_closed_at IS NULL RETURNING id AS id!
