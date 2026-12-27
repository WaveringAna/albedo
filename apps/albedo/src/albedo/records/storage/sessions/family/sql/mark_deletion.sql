-- albedo: binds subtree:INTEGER
WITH RECURSIVE captured(id) AS (
  SELECT @root
  UNION
  SELECT f.session FROM session_family f JOIN captured c ON f.parent=c.id
  WHERE @subtree=1
), unclaimed(allowed) AS MATERIALIZED (
  SELECT NOT EXISTS (
    SELECT 1 FROM sessions locked
    WHERE locked.id IN (SELECT id FROM captured) AND locked.deletion_id IS NOT NULL
  )
)
UPDATE sessions SET deletion_id=@token
WHERE id IN (SELECT id FROM captured)
  AND (SELECT allowed FROM unclaimed);
