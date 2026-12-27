SELECT id AS id!, outcome_code AS outcome_code!, outcome_detail AS outcome_detail!
FROM input_turns
WHERE session = @session AND state = 'failed' AND outcome_code IS NOT NULL AND outcome_detail IS NOT NULL;
