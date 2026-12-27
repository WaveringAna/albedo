-- returns: ProgressRow
-- albedo: columns done:INTEGER, total:INTEGER, pending:INTEGER
SELECT COALESCE(SUM(done), 0), COALESCE(SUM(total), 0),
       COALESCE(SUM(counted_through < watermark), 0)
FROM stats_backfill;
