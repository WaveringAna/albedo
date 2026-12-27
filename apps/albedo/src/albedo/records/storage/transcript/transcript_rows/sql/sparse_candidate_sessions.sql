SELECT DISTINCT session
FROM transcript NOT INDEXED
WHERE seq IN (
-- albedo: include candidate_rows.sql.inc
);
