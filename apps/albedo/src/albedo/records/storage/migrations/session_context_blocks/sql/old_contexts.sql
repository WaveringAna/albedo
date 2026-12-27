SELECT session, kind, context
FROM session_prompts
WHERE (session, kind) > (@after_session, @after_kind)
  AND substr(context, 1, 1) != X'5B'
ORDER BY session, kind
LIMIT @limit;
