WITH arrivals AS (
    SELECT m.id, m.recipient, p.seq,
      CASE WHEN p.seq IS NULL THEN m.created_at
        ELSE MAX(m.created_at) OVER (
          PARTITION BY m.recipient, p.seq IS NULL ORDER BY p.seq
          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        )
      END AS arrival
    FROM mail m
    LEFT JOIN pending_inputs p ON p.operation_id=m.id AND p.session=m.recipient
    WHERE m.delivered_at IS NULL AND m.dropped_at IS NULL
      AND (@scope = '' OR m.recipient IN (SELECT value FROM json_each(NULLIF(@scope, ''))))
      AND (m.recipient IN (SELECT session FROM pending_inputs)
        OR (@include_unpositioned = 'yes' AND m.recipient IN (
          SELECT recipient FROM mail
          WHERE delivered_at IS NULL AND dropped_at IS NULL AND position=0
        )))
  ), positions AS (
    SELECT id, ROW_NUMBER() OVER (
      PARTITION BY recipient ORDER BY arrival, seq IS NOT NULL, seq, id
    ) AS position
    FROM arrivals
  )
  UPDATE mail SET position=positions.position FROM positions WHERE mail.id=positions.id;
