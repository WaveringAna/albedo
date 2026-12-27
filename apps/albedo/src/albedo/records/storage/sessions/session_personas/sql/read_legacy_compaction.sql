SELECT CAST(CASE
  WHEN json_valid(persona_metadata)
    AND json_type(persona_metadata, '$.id') = 'text'
    AND json_valid(persona_snapshot)
    AND json_type(persona_snapshot, '$.compaction') = 'object'
  THEN 1
  ELSE 0
END AS INTEGER) AS has_compaction
FROM sessions
WHERE id = :session;
