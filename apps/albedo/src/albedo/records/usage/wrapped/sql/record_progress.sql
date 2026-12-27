-- albedo: binds done:INTEGER, total:INTEGER
UPDATE wrapped_snapshots SET job_done = @done, job_total = @total
WHERE year = @year AND job_started_at = @started;
