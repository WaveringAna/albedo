DELETE FROM operations
WHERE id IN (SELECT id FROM operations
WHERE terminal_at IS NOT NULL AND terminal_at<@before ORDER BY terminal_at LIMIT 128);
