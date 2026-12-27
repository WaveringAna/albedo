SELECT m.id AS id! FROM mail m JOIN operations o ON o.id = m.id
WHERE o.kind = 'acp_prompt' AND m.delivered_at IS NULL AND m.dropped_at IS NULL;
