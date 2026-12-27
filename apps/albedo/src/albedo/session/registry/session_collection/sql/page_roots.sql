-- returns: PageRootRow
-- albedo: binds ids:TEXT
WITH RECURSIVE lineage(session, id) AS (
  SELECT CAST(value AS TEXT), CAST(value AS TEXT) FROM json_each(@ids)
  UNION
  SELECT l.session, f.parent FROM session_family f JOIN lineage l ON f.session = l.id
)
SELECT l.session AS session!, l.id AS root_id!, s.family_revision AS family_revision!
FROM lineage l
JOIN sessions s ON s.id = l.id
WHERE NOT EXISTS (SELECT 1 FROM session_family f WHERE f.session = l.id);
