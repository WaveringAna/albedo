-- albedo: binds checkpoint:INTEGER, target:TEXT
UPDATE sessions SET (persona_snapshot,persona_metadata) = (
  SELECT snapshot,metadata FROM session_personas
  WHERE session = :source AND seq <= :checkpoint ORDER BY seq DESC LIMIT 1
) WHERE id = :target;
