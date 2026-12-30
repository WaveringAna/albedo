SELECT session, kind, instructions, context
FROM session_prompts
WHERE (session, kind) > (@after_session, @after_kind)
  AND instructions_packed IS NULL AND context_packed IS NULL
ORDER BY session, kind
LIMIT @limit;
