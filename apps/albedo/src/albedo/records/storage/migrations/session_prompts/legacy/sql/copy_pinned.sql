-- albedo: binds after:TEXT, through:TEXT
INSERT OR REPLACE INTO session_prompts(session, kind, instructions, context, head)
SELECT id, 'pinned', pinned_instructions, pinned_context, COALESCE(pinned_head, 0)
FROM sessions
WHERE id > @after AND id <= @through
  AND pinned_instructions IS NOT NULL AND pinned_context IS NOT NULL;
