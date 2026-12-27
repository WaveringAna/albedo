-- albedo: binds now:INTEGER, report:TEXT, kaomoji:TEXT
UPDATE wrapped_snapshots
SET utc_offset_minutes = @offset, computed_at = @now, report = @report, kaomoji = @kaomoji,
    job_offset = NULL, job_started_at = NULL, job_done = NULL, job_total = NULL, failed_at = NULL, failure = NULL
WHERE year = @year AND job_started_at = @started;
