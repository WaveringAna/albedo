-- albedo: add-columns
ALTER TABLE wrapped_snapshots ADD COLUMN job_done INTEGER;
ALTER TABLE wrapped_snapshots ADD COLUMN job_total INTEGER;
