SELECT m.id AS id! FROM mail m JOIN operations o ON o.id = m.id
WHERE m.recipient = @session AND o.delivery = 'pending' AND m.delivered_at IS NULL AND m.dropped_at IS NULL;
