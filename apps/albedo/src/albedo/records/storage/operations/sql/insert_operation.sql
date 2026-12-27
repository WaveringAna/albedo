INSERT INTO operations(id,fingerprint,kind,target,status,http_status,response,created_at,terminal_at,delivery,client_id)
VALUES (@id,@fingerprint,@kind,@target,@status,@http_status,@response,@created_at,@terminal_at,@delivery,@client_id);
