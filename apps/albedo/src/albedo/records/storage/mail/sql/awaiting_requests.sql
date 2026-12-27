SELECT DISTINCT recipient AS recipient! FROM mail
WHERE sender = @session AND kind = 'request' AND delivered_at IS NOT NULL;
