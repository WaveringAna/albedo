-- returns: RemoteRequestRow
-- albedo: binds session:TEXT
-- albedo: columns id:TEXT, session:TEXT, preview:TEXT, created_at:INTEGER, name:TEXT
WITH selected(id) AS (VALUES (@session)), owed AS (
-- albedo: include mesh_owed.sql.inc
)
SELECT o.id, o.sender AS session, substr(m.body, 1, 512) AS preview,
  m.created_at, m.sender_name AS name
FROM owed o JOIN mail m ON m.id = o.id;
