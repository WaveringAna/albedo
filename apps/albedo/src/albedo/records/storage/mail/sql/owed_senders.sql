SELECT DISTINCT sender AS sender! FROM mail
WHERE recipient = @recipient AND sender IS NOT NULL
  AND kind IN ('task', 'request', 'message') AND delivered_at IS NOT NULL;
