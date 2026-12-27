-- returns: PageBlockingRow
-- albedo: binds ids:TEXT
SELECT session AS session!, blocking_reason AS blocking_reason?
FROM (
  SELECT m.recipient AS session, o.blocking_reason,
    ROW_NUMBER() OVER (PARTITION BY m.recipient ORDER BY m.position, m.created_at) AS rn
  FROM mail m
  JOIN operations o ON o.id = m.id
  JOIN json_each(@ids) wanted ON wanted.value = m.recipient
  WHERE m.delivered_at IS NULL AND m.dropped_at IS NULL
    AND m.payload IS NOT NULL AND o.delivery = 'pending'
)
WHERE rn = 1;
