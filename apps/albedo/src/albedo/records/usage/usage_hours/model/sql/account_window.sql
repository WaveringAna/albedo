-- returns: LineRow
-- albedo: columns profile:TEXT, provider:TEXT, account:TEXT, model:TEXT, calls:INTEGER, errors:INTEGER, input_tokens:INTEGER, cached_input_tokens:INTEGER, cache_creation_tokens:INTEGER, output_tokens:INTEGER, reasoning_tokens:INTEGER
SELECT profile, provider, account, model,
       SUM(calls) AS calls,
       SUM(errors) AS errors,
       SUM(input_tokens) AS input_tokens,
       SUM(cached_input_tokens) AS cached_input_tokens,
       SUM(cache_creation_tokens) AS cache_creation_tokens,
       SUM(output_tokens) AS output_tokens,
       SUM(reasoning_tokens) AS reasoning_tokens
FROM usage_hours
WHERE hour_ms >= @since AND hour_ms < @until AND provider = @provider AND account = @account
GROUP BY 1, 2, 3, 4
ORDER BY SUM(input_tokens + output_tokens) DESC, 1, 2, 3, 4
LIMIT @page_size;
