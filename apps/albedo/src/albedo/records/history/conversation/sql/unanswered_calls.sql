-- albedo: binds limit:INTEGER
SELECT payload FROM transcript WHERE session=? AND turn_id=? ORDER BY seq DESC LIMIT @limit
