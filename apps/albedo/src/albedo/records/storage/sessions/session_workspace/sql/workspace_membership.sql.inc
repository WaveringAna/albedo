WHERE (id = @root OR COALESCE(desired_workspace, cwd) = @workspace)
  AND id IN (
    WITH RECURSIVE descendants(id) AS (
      SELECT @root
      UNION SELECT f.session FROM session_family f JOIN descendants d ON f.parent = d.id
    )
    SELECT id FROM descendants
  )
