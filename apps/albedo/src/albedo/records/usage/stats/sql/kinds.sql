-- returns: KindRow
-- albedo: columns kind:TEXT, name:TEXT, count:INTEGER
SELECT kind, CASE kind WHEN 'ended' THEN name ELSE '' END AS name, SUM(count) AS count
FROM stats_hours
WHERE hour_ms >= @since AND hour_ms < @until
GROUP BY 1, 2;
