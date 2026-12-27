SELECT m.id AS id! FROM mail m JOIN operations o ON o.id = m.id JOIN sessions s ON s.id = m.recipient
WHERE s.deletion_id = @claim AND o.delivery = 'pending' AND m.delivered_at IS NULL AND m.dropped_at IS NULL;
