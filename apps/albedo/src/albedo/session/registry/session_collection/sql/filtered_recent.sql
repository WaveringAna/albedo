-- returns: CollectionPageRow
-- albedo: binds limit:INTEGER
SELECT s.id AS id!, s.opens, COALESCE(s.activity_at,0) AS activity! FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1 /* albedo: predicates */ ORDER BY activity DESC,s.id ASC LIMIT @limit
