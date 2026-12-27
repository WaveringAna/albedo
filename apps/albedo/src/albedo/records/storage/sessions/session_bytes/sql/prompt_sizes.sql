-- returns: SessionSizeRow
SELECT session AS session?, COALESCE(SUM(octet_length(context)), 0) AS bytes FROM session_prompts WHERE kind = 'pinned' GROUP BY session;
