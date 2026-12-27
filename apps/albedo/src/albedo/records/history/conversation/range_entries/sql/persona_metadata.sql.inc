  CASE WHEN EXISTS(SELECT 1 FROM session_personas p WHERE p.session=t.session)
    THEN (SELECT p.metadata FROM session_personas p WHERE p.session=t.session AND p.seq<=t.seq ORDER BY p.seq DESC LIMIT 1)
    ELSE (SELECT persona_metadata FROM sessions WHERE id=t.session)
  END AS speaker_metadata?
