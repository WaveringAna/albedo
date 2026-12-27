SELECT t.id AS id!, t.state, t.started_at, t.ended_at, t.outcome_code, t.outcome_detail
FROM input_turns t JOIN operations o ON o.turn_id = t.id
WHERE o.id = @id;
