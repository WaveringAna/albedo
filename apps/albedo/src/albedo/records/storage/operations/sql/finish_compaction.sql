UPDATE operations SET response=@response,http_status=200,terminal_at=@terminal_at
WHERE id=@id AND kind='compaction' AND terminal_at IS NULL;
