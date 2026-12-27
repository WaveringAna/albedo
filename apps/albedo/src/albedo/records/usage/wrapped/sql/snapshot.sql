-- returns: SnapshotRow
-- albedo: columns utc_offset_minutes:INTEGER, computed_at:INTEGER?, report:TEXT?, kaomoji:TEXT?, job_offset:INTEGER?, job_started_at:INTEGER?, failed_at:INTEGER?, failure:TEXT?, job_done:INTEGER?, job_total:INTEGER?
SELECT utc_offset_minutes, computed_at, report, kaomoji, job_offset, job_started_at, failed_at, failure, job_done, job_total
FROM wrapped_snapshots
WHERE year = @year;
