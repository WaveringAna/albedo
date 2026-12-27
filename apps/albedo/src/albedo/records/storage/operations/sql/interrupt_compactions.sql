UPDATE operations SET response=json_set(response,'$.state','interrupted'),http_status=200,terminal_at=@terminal_at
WHERE target=@session AND kind='compaction' AND terminal_at IS NULL;
