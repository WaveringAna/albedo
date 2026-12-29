-- albedo: binds child:TEXT, parent:TEXT
-- albedo: columns asked:INTEGER?, answered:INTEGER?
WITH selected(id) AS (VALUES (@parent), (@child)), owed AS (
-- albedo: include mesh_owed.sql.inc
), awaiting AS (
-- albedo: include mesh_awaiting.sql.inc
)
SELECT CASE
    WHEN substr(@parent, 65, 1) = '~' THEN
      (SELECT delivered_at FROM owed WHERE session = @child AND sender = @parent)
    WHEN substr(@child, 65, 1) = '~' THEN
      (SELECT created_at FROM awaiting WHERE session = @parent AND recipient = @child)
    ELSE (SELECT MAX(delivered_at) FROM mail
      WHERE recipient = @child AND sender = @parent AND kind IN ('task', 'request'))
  END AS asked,
  (SELECT MAX(created_at) FROM mail WHERE recipient = @parent AND sender = @child) AS answered;
