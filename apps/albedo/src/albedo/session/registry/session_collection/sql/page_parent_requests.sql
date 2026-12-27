-- returns: PageParentRequestRow
-- albedo: binds ids:TEXT
SELECT session AS session!, id AS id!, preview AS preview!
FROM (
  SELECT m.recipient AS session, m.id AS id, CAST(substr(m.body, 1, 512) AS TEXT) AS preview,
    ROW_NUMBER() OVER (PARTITION BY m.recipient ORDER BY m.created_at DESC, m.id DESC) AS rn
  FROM mail m
  JOIN session_family f ON f.session = m.recipient AND f.parent = m.sender
  JOIN json_each(@ids) wanted ON wanted.value = m.recipient
  WHERE m.kind IN ('task', 'request', 'message') AND m.delivered_at IS NOT NULL
)
WHERE rn = 1;
