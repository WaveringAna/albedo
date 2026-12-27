-- albedo: columns id:TEXT, bytes:INTEGER
SELECT id, COALESCE(octet_length(pinned_context), 0) AS bytes
FROM sessions ORDER BY id;
