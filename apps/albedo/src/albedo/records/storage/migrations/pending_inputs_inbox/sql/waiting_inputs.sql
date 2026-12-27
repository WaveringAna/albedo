SELECT p.operation_id AS id!, p.session, p.payload, p.accepted_at,
  CAST(EXISTS(SELECT 1 FROM mail m WHERE m.id = p.operation_id) AS INTEGER) AS stored!
FROM pending_inputs p
WHERE (@scope = '' OR p.session IN (SELECT value FROM json_each(NULLIF(@scope, ''))))
ORDER BY p.seq;
