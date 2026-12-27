SELECT s.id AS id!, COALESCE(f.name,NULLIF(s.name,''),s.title) AS name! FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id=?
