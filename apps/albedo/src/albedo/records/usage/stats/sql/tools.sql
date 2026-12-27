-- returns: NameRow
-- albedo: columns name:TEXT, count:INTEGER
SELECT name, SUM(count) AS count
FROM stats_hours
WHERE hour_ms >= @since AND hour_ms < @until AND kind = 'tool'
GROUP BY name
ORDER BY 2 DESC, 1
LIMIT @page_size;
