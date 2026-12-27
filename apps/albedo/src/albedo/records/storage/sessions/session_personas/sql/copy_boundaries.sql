-- albedo: binds checkpoint:INTEGER
WITH source_rows AS (
  SELECT seq,ROW_NUMBER() OVER (ORDER BY seq) AS ordinal
  FROM transcript WHERE session = :source AND seq <= :checkpoint
),target_rows AS (
  SELECT seq,ROW_NUMBER() OVER (ORDER BY seq) AS ordinal FROM transcript WHERE session = :target
)
INSERT INTO session_personas(session,seq,snapshot,metadata)
SELECT :target,t.seq,p.snapshot,p.metadata FROM session_personas p
JOIN source_rows s ON s.seq=p.seq JOIN target_rows t ON t.ordinal=s.ordinal
WHERE p.session = :source AND p.seq > 0;
