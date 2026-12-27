UPDATE sessions SET input_order = latest.acceptance_order
FROM (
  SELECT target, MAX(acceptance_order) AS acceptance_order
  FROM operations GROUP BY target
) AS latest
WHERE latest.target = sessions.id AND sessions.input_order < latest.acceptance_order;
