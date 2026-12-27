-- albedo: binds year:INTEGER, offset:INTEGER, now:INTEGER, expired:INTEGER
-- albedo: columns year:INTEGER
INSERT INTO wrapped_snapshots(year, job_offset, job_started_at)
VALUES(@year, @offset, @now)
ON CONFLICT(year) DO UPDATE SET job_offset = excluded.job_offset, job_started_at = excluded.job_started_at,
  job_done = NULL, job_total = NULL
WHERE wrapped_snapshots.job_started_at IS NULL OR wrapped_snapshots.job_started_at < @expired
RETURNING year;
