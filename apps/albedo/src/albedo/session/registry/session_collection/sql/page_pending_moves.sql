-- returns: PagePendingMoveRow
-- albedo: binds checklist_state:TEXT ids:TEXT
SELECT CAST(s.value AS TEXT) AS session!, m.id AS id!, m.target AS target!
FROM moves m, json_each(m.sessions) s
WHERE m.state = @checklist_state
  AND s.value IN (SELECT value FROM json_each(@ids));
