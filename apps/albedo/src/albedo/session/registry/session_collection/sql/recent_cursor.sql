-- albedo: fragment
AND (COALESCE(s.activity_at,0)<? OR (COALESCE(s.activity_at,0)=? AND s.id>?))
