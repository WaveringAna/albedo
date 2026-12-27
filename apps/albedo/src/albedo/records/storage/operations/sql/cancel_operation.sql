UPDATE operations SET delivery='cancelled',terminal_at=@terminal_at,blocking_reason=NULL
WHERE id=@id AND delivery='pending';
