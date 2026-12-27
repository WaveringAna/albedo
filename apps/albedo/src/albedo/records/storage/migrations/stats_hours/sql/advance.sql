-- albedo: binds source:TEXT, through:INTEGER, rows:INTEGER
UPDATE stats_backfill
SET counted_through = @through, done = MIN(total, done + @rows)
WHERE source = @source;
