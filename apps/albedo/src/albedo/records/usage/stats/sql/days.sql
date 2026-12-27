-- returns: DayRow
-- albedo: columns day:INTEGER, turns:INTEGER, typed:INTEGER
SELECT (hour_ms + @offset_ms) / 86400000 AS day,
       SUM(CASE kind WHEN 'turn' THEN count ELSE 0 END) AS turns,
       SUM(CASE kind WHEN 'typed' THEN count ELSE 0 END) AS typed
FROM stats_hours
WHERE hour_ms >= @since AND hour_ms < @until AND kind IN ('turn', 'typed')
GROUP BY 1
ORDER BY 1;
