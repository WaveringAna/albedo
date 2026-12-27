UPDATE sessions SET stage=?,activity_at=?,activity_seq=(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions) WHERE id=?
