-- albedo: fragment
AND (COALESCE(f.depth,0)<? OR (COALESCE(f.depth,0)=? AND s.id>?))
