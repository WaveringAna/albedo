SELECT id AS id!, COALESCE(NULLIF(name,''),title) AS title!,
  cwd AS workspace, created_at, activity_at
FROM sessions ORDER BY id
