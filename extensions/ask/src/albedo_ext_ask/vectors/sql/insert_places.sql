-- `places` is a JSON list of a seq, a line and a hash in hexadecimal each.
INSERT OR IGNORE INTO ask_places(ask_session, seq, line, vector_id)
SELECT @ask_session, place.value->>0, place.value->>1, ask_vectors.id
FROM json_each(@places) AS place
JOIN ask_vectors ON ask_vectors.hash=unhex(place.value->>2)
