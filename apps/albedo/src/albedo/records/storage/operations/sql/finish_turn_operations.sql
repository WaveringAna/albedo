UPDATE operations SET terminal_at=(SELECT ended_at FROM input_turns
WHERE id=@turn_id)
WHERE turn_id=@turn_id AND delivery='committed' AND terminal_at IS NULL AND EXISTS(SELECT 1 FROM input_turns
WHERE id=@turn_id AND ended_at IS NOT NULL);
