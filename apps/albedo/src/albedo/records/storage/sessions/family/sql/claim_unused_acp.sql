-- albedo: binds id:TEXT, created_at:INTEGER
UPDATE sessions SET deletion_id=@deletion_id
WHERE id IN (
  SELECT id FROM unused_acp_candidates WHERE id=@id AND created_at<=@created_at
)
RETURNING id AS id!;
