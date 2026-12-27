INSERT INTO transfer_occurrences(kind,origin,key,transfer,detail) VALUES(?,?,?,?,?) ON CONFLICT DO NOTHING RETURNING 1 AS recorded!
