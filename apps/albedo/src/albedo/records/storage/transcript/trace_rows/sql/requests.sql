-- albedo: binds limit:INTEGER
-- returns: RequestRow
SELECT id,CAST(CASE WHEN seq<=@upper THEN seq END AS INTEGER) AS seq?,kind,profile,provider,model,effort,
started_ms,finished_ms AS finished_ms!,outcome,status,input_tokens,cached_input_tokens,cache_creation_tokens,
output_tokens,reasoning_tokens,total_tokens
FROM provider_requests
WHERE session=@session AND id>@after AND id<=@request_upper
AND ((seq>=@first AND seq<=@upper)
  OR ((seq IS NULL OR seq>@upper)
    AND id>(SELECT COALESCE(MAX(id),0) FROM provider_requests
      WHERE session=@session AND seq IS NOT NULL AND seq<@first AND id<=@request_upper)))
ORDER BY id LIMIT @limit;
