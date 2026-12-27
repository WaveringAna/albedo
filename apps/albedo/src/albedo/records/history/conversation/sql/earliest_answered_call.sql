SELECT CAST(MIN(seq) AS INTEGER) AS position?
FROM (SELECT MAX(seq) AS seq FROM transcript_calls WHERE session=@session
AND call_id IN (SELECT value FROM json_each(@call_ids)) GROUP BY call_id)
