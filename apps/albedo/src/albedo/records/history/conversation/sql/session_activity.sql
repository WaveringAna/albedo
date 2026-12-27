SELECT id AS id!, COALESCE(activity_at,created_at,0) AS activity! FROM sessions WHERE stage != @importing
