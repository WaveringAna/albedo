-- returns: SessionSizeRow
SELECT session AS session?, COALESCE(SUM(octet_length(payload)), 0) AS bytes FROM transcript_traces GROUP BY session;
