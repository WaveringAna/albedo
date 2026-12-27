-- albedo: binds candidate_limit:INTEGER
SELECT COUNT(*) AS count
FROM (
-- albedo: include candidate_rows.sql.inc
  LIMIT @candidate_limit
);
