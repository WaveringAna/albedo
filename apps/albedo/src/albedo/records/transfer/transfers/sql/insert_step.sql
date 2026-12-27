UPDATE sessions SET stage=@importing WHERE id IN (SELECT value FROM json_each(@sessions_json))
