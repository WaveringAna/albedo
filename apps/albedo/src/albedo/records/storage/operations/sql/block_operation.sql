UPDATE operations SET blocking_reason=@blocking_reason
WHERE id=@id AND delivery='pending';
