-- returns: SessionCountRow
-- albedo: binds ids:TEXT
WITH selected(id) AS (SELECT value FROM json_each(CAST(@ids AS TEXT))), pairs AS (
  SELECT
    m.sender AS session,
    m.recipient AS target,
    MAX(CASE WHEN m.kind IN ('task', 'request') THEN 1 ELSE 0 END) AS has_request,
    MAX(CASE
      WHEN m.kind IN ('task', 'request') OR f.session IS NOT NULL
      THEN m.delivered_at
    END) AS asked
  FROM mail m
  LEFT JOIN session_family f ON f.session = m.recipient AND f.parent = m.sender
  WHERE m.sender IN (SELECT id FROM selected)
    AND m.delivered_at IS NOT NULL
    AND m.kind IN ('task', 'request', 'message')
  GROUP BY m.sender, m.recipient
  HAVING has_request = 1
), open AS (
  SELECT p.session
  FROM pairs p
  WHERE p.asked IS NOT NULL
    AND NOT EXISTS (
      SELECT 1 FROM mail r
      WHERE r.recipient = p.session AND r.sender = p.target AND r.created_at >= p.asked
    )
  UNION ALL
  SELECT session FROM (
-- albedo: include mesh_awaiting.sql.inc
  )
)
SELECT session AS session!, CAST(COUNT(*) AS INTEGER) AS count!
FROM open GROUP BY session;
