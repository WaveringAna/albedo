SELECT CAST(peer_closed_at IS NOT NULL AS INTEGER) AS closed! FROM sessions WHERE id=?
