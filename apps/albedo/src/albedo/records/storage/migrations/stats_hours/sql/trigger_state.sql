-- 0 when the triggers are missing, 1 when the ones an older build installed
-- after its blocking backfill are there, 2 when they skip the rows waiting
-- for the backfill.
SELECT COALESCE((
  SELECT CASE WHEN sql LIKE '%stats_backfill%' THEN 2 ELSE 1 END
  FROM sqlite_master WHERE type = 'trigger' AND name = 'transcript_stats'
), 0) AS state!;
