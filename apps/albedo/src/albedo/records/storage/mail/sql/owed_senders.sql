-- albedo: binds recipient:TEXT
-- albedo: columns sender:TEXT
WITH selected(id) AS (VALUES (@recipient)), local AS (
-- albedo: include local_owed.sql.inc
), mesh AS (
-- albedo: include mesh_owed.sql.inc
)
SELECT sender FROM local UNION ALL SELECT sender FROM mesh;
