SELECT m.id AS id!, m.recipient AS session!, m.payload AS payload!,
  m.created_at AS accepted_at!, o.acceptance_order AS acceptance_order!,
  o.kind, o.blocking_reason, o.client_id
FROM mail m JOIN operations o ON o.id = m.id
WHERE m.recipient = @session AND m.delivered_at IS NULL AND m.dropped_at IS NULL
  AND m.payload IS NOT NULL AND o.delivery = 'pending'
ORDER BY m.position, m.created_at;
