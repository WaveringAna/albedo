SELECT DISTINCT provider, account
FROM usage_hours
WHERE hour_ms >= @since AND hour_ms < @until
ORDER BY 1,2 LIMIT @page_size
