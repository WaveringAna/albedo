-- returns: ModelRow
-- albedo: columns model:TEXT, calls:INTEGER, output_tokens:INTEGER
SELECT model, SUM(calls) AS calls, SUM(output_tokens) AS output_tokens
FROM usage_hours
WHERE hour_ms >= @since AND hour_ms < @until
GROUP BY model
ORDER BY 2 DESC, 1
LIMIT @page_size;
