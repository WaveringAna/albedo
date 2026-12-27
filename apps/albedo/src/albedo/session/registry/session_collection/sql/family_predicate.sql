-- albedo: fragment
AND s.id IN (WITH RECURSIVE members(id) AS (SELECT ? UNION SELECT f.session FROM session_family f JOIN members m ON f.parent=m.id) SELECT id FROM members)
