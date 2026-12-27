SELECT CAST(1 AS INTEGER) AS is_child
FROM session_family
WHERE session = @session AND parent = @parent
LIMIT 1;
