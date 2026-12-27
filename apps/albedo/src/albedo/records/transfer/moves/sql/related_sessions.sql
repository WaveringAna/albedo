SELECT 1 AS related
FROM moves m, json_each(m.sessions) s
WHERE m.target = @target AND m.state IN (@checklist_state, @active_state)
  AND (
    EXISTS (SELECT 1 FROM session_family f JOIN sessions o ON o.id = f.parent
      WHERE f.session = s.value AND o.moved IS NULL
        AND f.parent NOT IN (SELECT value FROM json_each(m.sessions)))
    OR EXISTS (SELECT 1 FROM session_family f JOIN sessions o ON o.id = f.session
      WHERE f.parent = s.value AND o.moved IS NULL
        AND f.session NOT IN (SELECT value FROM json_each(m.sessions)))
    OR EXISTS (SELECT 1 FROM mail l JOIN sessions o ON o.id = l.sender
      WHERE l.recipient = s.value AND o.moved IS NULL
        AND l.sender NOT IN (SELECT value FROM json_each(m.sessions)))
  )
LIMIT 1;
