SELECT s.id AS id!, COALESCE(f.depth,0) AS depth!
FROM sessions s LEFT JOIN session_family f ON f.session=s.id
WHERE 1 /* albedo: predicates */ AND s.deletion_id=@token
ORDER BY depth DESC,s.id LIMIT 200;
