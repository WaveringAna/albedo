SELECT CAST(COALESCE(SUM(closed_at IS NULL),0) AS INTEGER) AS open!, CAST(COALESCE(SUM(name=@name),0) AS INTEGER) AS taken! FROM session_family WHERE parent=@parent
