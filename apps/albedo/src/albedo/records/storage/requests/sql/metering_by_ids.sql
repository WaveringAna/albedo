SELECT id, model, head_hash, replaced, projection_hash, strategy, input_tokens,
  output_tokens
FROM provider_requests
WHERE session = @session AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
