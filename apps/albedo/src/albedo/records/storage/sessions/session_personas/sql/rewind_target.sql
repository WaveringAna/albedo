-- albedo: columns snapshot:TEXT?, metadata:TEXT?, changed:INTEGER
SELECT p.snapshot,p.metadata,s.persona_snapshot IS NOT p.snapshot AS changed
FROM session_personas p JOIN sessions s ON s.id=p.session
WHERE p.session = :session AND p.seq <= :through ORDER BY p.seq DESC LIMIT 1;
