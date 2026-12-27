DELETE FROM input_turns
WHERE id IN (SELECT t.id FROM input_turns t
WHERE t.ended_at<@before AND NOT EXISTS(SELECT 1 FROM sessions s
WHERE s.id=t.session) AND NOT EXISTS(SELECT 1 FROM operations o
WHERE o.turn_id=t.id) LIMIT 128);
