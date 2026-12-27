-- returns: AgentSnapshotRow
-- albedo: binds ids:TEXT
SELECT
  s.id AS id!,
  COALESCE(f.name, NULLIF(s.name, ''), s.title) AS name!,
  COALESCE(s.desired_workspace, s.cwd) AS cwd!,
  NULLIF(s.role, '') AS role?,
  s.started_by AS started_by?,
  s.pinned AS pinned!,
  s.usage_prompt_tokens AS prompt_tokens?,
  s.persona_metadata AS persona_metadata?,
  CAST(CASE
    WHEN json_valid(s.persona_metadata)
      AND json_type(s.persona_metadata, '$.id') = 'text'
      AND json_valid(s.persona_snapshot)
      AND json_type(s.persona_snapshot, '$.compaction') = 'object'
    THEN 1
    ELSE 0
  END AS INTEGER) AS has_legacy_compaction!,
  f.parent AS parent?,
  COALESCE(pf.name, NULLIF(p.name, ''), p.title) AS parent_name?,
  f.depth AS depth?,
  CAST(CASE
    WHEN f.session IS NOT NULL THEN f.closed_at IS NOT NULL
    ELSE s.peer_closed_at IS NOT NULL
  END AS INTEGER) AS closed!
FROM sessions s
LEFT JOIN session_family f ON f.session = s.id
LEFT JOIN sessions p ON p.id = f.parent
LEFT JOIN session_family pf ON pf.session = p.id
WHERE s.id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
