-- returns: PageSessionRow
-- albedo: binds ids:TEXT
SELECT s.id AS id!,
  COALESCE(NULLIF(s.name, ''), NULLIF(s.title, ''), 'new session') AS info_title!,
  s.name AS name?,
  s.title AS automatic_name!,
  s.cwd AS cwd!,
  COALESCE(s.desired_workspace, s.cwd) AS workspace!,
  COALESCE(s.provider, '') AS provider!,
  s.model AS model!,
  s.protocol AS protocol!,
  s.stage AS stage!,
  s.last_assistant_at AS last_assistant_at?,
  s.effort AS effort?,
  s.tier AS tier?,
  s.fast AS fast!,
  s.cyber_access AS cyber_access?,
  s.context_window AS context_window?,
  s.live_output AS live_output?,
  s.config_revision AS revision!,
  s.family_revision AS family_revision!,
  s.pinned AS pinned!,
  s.pin_order AS pin_order?,
  s.archived AS archived!,
  s.opens AS opens!,
  s.created_at AS created?,
  s.activity_at AS activity?,
  s.preview_text AS preview_text!,
  COALESCE(s.transcript_count, 0) AS transcript_count!,
  s.preview_truncated AS preview_truncated!,
  s.persona_metadata AS persona_metadata?,
  CAST(CASE
    WHEN json_valid(s.persona_metadata)
      AND json_type(s.persona_metadata, '$.id') = 'text'
      AND json_valid(s.persona_snapshot)
      AND json_type(s.persona_snapshot, '$.compaction') = 'object'
    THEN 1
    ELSE 0
  END AS INTEGER) AS has_legacy_compaction!,
  s.acp AS acp!,
  s.moved AS moved?,
  s.role AS role!,
  s.started_by AS started_by?,
  s.peer_closed_at AS peer_closed_at?,
  f.parent AS parent?,
  f.name AS family_name?,
  f.depth AS family_depth?,
  f.closed_at AS family_closed_at?
FROM json_each(@ids) wanted
JOIN sessions s ON s.id = wanted.value
LEFT JOIN session_family f ON f.session = s.id
ORDER BY wanted.key ASC;
