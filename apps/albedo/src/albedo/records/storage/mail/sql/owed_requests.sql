SELECT DISTINCT sender AS sender! FROM mail
WHERE recipient = @session AND sender IS NOT NULL AND kind = 'request' AND delivered_at IS NOT NULL;
