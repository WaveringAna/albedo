-- returns: SlotRow
-- albedo: columns weekday:INTEGER, hour:INTEGER, typed:INTEGER
SELECT ((hour_ms + @offset_ms) / 86400000 + 3) % 7 AS weekday,
       (hour_ms + @offset_ms) / 3600000 % 24 AS hour,
       SUM(count) AS typed
FROM stats_hours
WHERE hour_ms >= @since AND hour_ms < @until AND kind = 'typed'
GROUP BY 1, 2;
