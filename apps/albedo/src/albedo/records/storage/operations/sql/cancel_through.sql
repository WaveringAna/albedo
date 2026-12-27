SELECT m.id AS id! FROM mail m JOIN operations o ON o.id = m.id
WHERE m.recipient = @session AND o.delivery = 'pending' AND o.acceptance_order <= @through_order AND m.delivered_at IS NULL AND m.dropped_at IS NULL
ORDER BY o.acceptance_order;
