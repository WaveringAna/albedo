-- albedo: fragment
-- A session matches when its title, its id prefix, or its working directory's
-- last segment (the basename) holds the text. The path check runs first so the
-- segment walk only runs on a candidate row.
AND (
  instr(lower(COALESCE(s.name,f.name,s.title)),lower(?))>0
  OR instr(lower(s.id),lower(?))=1
  OR (
    instr(lower(COALESCE(s.cwd,'')),lower(?))>0
    AND instr(lower(COALESCE((
      WITH RECURSIVE remaining(path) AS (
        SELECT s.cwd
        UNION ALL
        SELECT substr(path,instr(path,'/')+1) FROM remaining WHERE instr(path,'/')>0
      )
      SELECT path FROM remaining ORDER BY length(path) LIMIT 1
    ),'')),lower(?))>0
  )
)
