-- albedo: binds now:INTEGER, failure:TEXT
UPDATE wrapped_snapshots
SET job_started_at = NULL, job_done = NULL, job_total = NULL, failed_at = @now, failure = @failure
WHERE year = @year AND job_started_at = @started;
