-- albedo: binds offset_ms:INTEGER, since:INTEGER, until:INTEGER
-- albedo: columns days:INTEGER
-- The days with a turn read from the turns themselves, bucketed as
-- `stats_hours` buckets them, while the backfill has still to count them.
SELECT COUNT(DISTINCT (i.started_at / 3600000 * 3600000 + @offset_ms) / 86400000)
FROM input_turns i JOIN sessions s ON s.id = i.session AND s.stage <> 'importing'
WHERE i.started_at / 3600000 * 3600000 >= @since AND i.started_at / 3600000 * 3600000 < @until;
