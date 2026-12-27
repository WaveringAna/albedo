-- albedo: binds now:INTEGER, until:INTEGER, cap:INTEGER, group:TEXT
UPDATE mail INDEXED BY mail_waiting
SET held_until = min(@until, created_at + @cap)
WHERE recipient = @recipient AND key = @group AND kind = 'event' AND
-- albedo: include waiting.sql.inc
AND (held_until IS NULL OR held_until != min(@until, created_at + @cap))
AND (@typing = 'no' OR (held_until > @now AND held_until < min(@until, created_at + @cap)))
RETURNING id AS id!;
