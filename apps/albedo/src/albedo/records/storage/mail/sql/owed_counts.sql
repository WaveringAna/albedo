-- returns: SessionCountRow
-- albedo: binds ids:TEXT
WITH selected(id) AS (SELECT value FROM json_each(CAST(@ids AS TEXT))),
local AS (
-- albedo: include local_owed.sql.inc
), mesh AS (
-- albedo: include mesh_owed.sql.inc
)
SELECT session AS session!, CAST(COUNT(*) AS INTEGER) AS count!
FROM (SELECT session FROM local UNION ALL SELECT session FROM mesh)
GROUP BY session;
