-- albedo: binds after:TEXT, through:TEXT
INSERT INTO session_prompts(session, kind, instructions, context, tools)
SELECT id, 'known', known_instructions, known_context, known_tools
FROM sessions
WHERE id > @after AND id <= @through
  AND known_instructions IS NOT NULL AND known_context IS NOT NULL AND known_tools IS NOT NULL
ON CONFLICT(session, kind) DO UPDATE SET
  instructions = excluded.instructions, context = excluded.context, tools = excluded.tools;
