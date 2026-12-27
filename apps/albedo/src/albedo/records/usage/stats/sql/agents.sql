-- returns: AgentsRow
-- albedo: columns subagents:INTEGER, parents:INTEGER, depth:INTEGER
SELECT COUNT(*) AS subagents, COUNT(DISTINCT parent) AS parents, COALESCE(MAX(depth), 0) AS depth
FROM session_family
WHERE created_at >= @since AND created_at < @until;
