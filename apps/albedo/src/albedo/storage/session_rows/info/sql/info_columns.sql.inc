id AS id!, COALESCE(NULLIF(name, ''), NULLIF(title, ''), 'new session') AS title!,
cwd, COALESCE(provider, '') AS provider!, model, protocol, stage,
last_assistant_at, effort, tier, fast, cyber_access,
persona_metadata,
CAST(CASE
  WHEN json_valid(persona_metadata)
    AND json_type(persona_metadata, '$.id') = 'text'
    AND json_valid(persona_snapshot)
    AND json_type(persona_snapshot, '$.compaction') = 'object'
  THEN 1
  ELSE 0
END AS INTEGER) AS has_legacy_compaction!,
