SELECT id, output_tokens AS output_tokens!
FROM provider_requests
WHERE session = @session AND output_tokens IS NOT NULL
  AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
