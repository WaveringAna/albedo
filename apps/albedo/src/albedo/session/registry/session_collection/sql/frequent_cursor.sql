-- albedo: fragment
AND (s.opens<? OR (s.opens=? AND (COALESCE(s.activity_at,0)<? OR (COALESCE(s.activity_at,0)=? AND s.id>?))))
