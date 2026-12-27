-- albedo: fragment
-- albedo: slots sessions
WITH transfer_scope(id) AS ({{sessions}}), transfer_workspace(path) AS (VALUES (?)), transfer_images(hash) AS (SELECT value FROM json_each(?))
