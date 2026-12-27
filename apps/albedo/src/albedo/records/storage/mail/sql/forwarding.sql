SELECT o.host, o.direction, p.unreachable_since AS unreachable_since?, p.collected_at AS collected_at?
FROM mail_outbox o LEFT JOIN mail_peers p ON p.peer = o.peer
WHERE o.id = @id AND o.delivered_at IS NULL AND o.bounced_at IS NULL;
