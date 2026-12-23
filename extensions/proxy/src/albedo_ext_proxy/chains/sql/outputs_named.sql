-- returns: OutputRow
SELECT id, profile, output FROM proxy_responses
WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
  AND last_used >= @cutoff
