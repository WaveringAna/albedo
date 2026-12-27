-- Every row that exists now waits for the backfill; the triggers count the rest.
INSERT OR REPLACE INTO stats_backfill(source, counted_through, watermark, done, total)
SELECT 'input_turns', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM input_turns
UNION ALL SELECT 'sessions', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM sessions
UNION ALL SELECT 'cells', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM cells
UNION ALL SELECT 'transcript_calls', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM transcript_calls
UNION ALL SELECT 'transcript', 0, COALESCE(MAX(seq), 0), 0, COUNT(*) FROM transcript;
