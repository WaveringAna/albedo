SELECT m.id AS id!, m.target
FROM moves m, json_each(m.sessions) s
WHERE m.state = @checklist_state AND value = @session;
