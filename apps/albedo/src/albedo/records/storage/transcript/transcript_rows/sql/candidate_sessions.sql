SELECT DISTINCT session
FROM transcript INDEXED BY transcript_session
WHERE seq IN (
-- albedo: include candidate_rows.sql.inc
);
