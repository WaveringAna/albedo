INSERT OR IGNORE INTO move_occurrences(move, kind, origin, key)
SELECT m.id, @schedule_kind, @origin, @occurrence_key
FROM moves m, json_each(m.sessions) s
WHERE s.value = @session AND m.state IN (@exporting_state, @copying_state, @activating_state, @checklist_state);
