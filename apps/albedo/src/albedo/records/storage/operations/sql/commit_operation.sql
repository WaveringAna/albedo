UPDATE operations SET delivery='committed',terminal_at=NULL,committed_seq=@committed_seq,turn_id=@turn_id,blocking_reason=NULL
WHERE id=@id AND delivery='pending';
