SELECT CAST(COALESCE(cached_input_tokens, 0) + cache_write_1h_tokens AS INTEGER) AS "tokens!"
FROM provider_requests
WHERE head_hash = @head_hash AND model = @model AND profile = @profile
  AND cache_write_1h_tokens > 0
ORDER BY id DESC LIMIT 1;
