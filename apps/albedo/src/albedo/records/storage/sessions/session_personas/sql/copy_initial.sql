INSERT INTO session_personas(session,seq,snapshot,metadata)
SELECT :target,0,snapshot,metadata FROM session_personas
WHERE session = :source AND seq < COALESCE((
  SELECT MIN(seq) FROM transcript WHERE session = :source AND seq <= :checkpoint
),1) ORDER BY seq DESC LIMIT 1;
