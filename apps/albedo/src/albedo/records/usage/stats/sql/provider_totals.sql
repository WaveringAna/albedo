-- returns: ProviderRow
-- albedo: columns calls:INTEGER, errors:INTEGER, input_tokens:INTEGER, cached_input_tokens:INTEGER, output_tokens:INTEGER, reasoning_tokens:INTEGER
SELECT COALESCE(SUM(calls), 0) AS calls,
       COALESCE(SUM(errors), 0) AS errors,
       COALESCE(SUM(input_tokens), 0) AS input_tokens,
       COALESCE(SUM(cached_input_tokens), 0) AS cached_input_tokens,
       COALESCE(SUM(output_tokens), 0) AS output_tokens,
       COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens
FROM usage_hours
WHERE hour_ms >= @since AND hour_ms < @until;
