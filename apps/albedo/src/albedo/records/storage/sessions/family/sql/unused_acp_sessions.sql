-- albedo: binds created_at:INTEGER
SELECT id AS id! FROM unused_acp_candidates WHERE created_at<=@created_at;
