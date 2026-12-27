-- albedo: fragment
-- albedo: slots column
CASE typeof({{column}}) WHEN 'null' THEN 1 WHEN 'integer' THEN 9 WHEN 'real' THEN 9 ELSE 5 + octet_length({{column}}) END
