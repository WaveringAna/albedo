-- returns: SourceRow
-- albedo: columns source:TEXT, counted_through:INTEGER, watermark:INTEGER
-- The small tables first, so turns, days and sessions are whole early.
SELECT source, counted_through, watermark
FROM stats_backfill
WHERE counted_through < watermark
ORDER BY CASE source WHEN 'input_turns' THEN 0 WHEN 'sessions' THEN 1 WHEN 'cells' THEN 2
                     WHEN 'transcript_calls' THEN 3 ELSE 4 END
LIMIT 1;
