-- returns: SessionSizeRow
SELECT session AS session?, COALESCE(SUM(octet_length(context) + COALESCE(octet_length(context_packed), 0)), 0) AS bytes FROM session_prompts WHERE kind = 'pinned' GROUP BY session;
