UPDATE wrapped_snapshots SET job_started_at = NULL, job_done = NULL, job_total = NULL WHERE job_started_at IS NOT NULL;
