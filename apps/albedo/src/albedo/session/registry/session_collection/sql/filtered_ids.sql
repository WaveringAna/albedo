SELECT s.id AS id! FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1 /* albedo: predicates */
