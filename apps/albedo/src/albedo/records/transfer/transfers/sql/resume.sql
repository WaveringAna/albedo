SELECT id AS id!, state AS state! FROM transfers WHERE role=@role AND state IN (@importing,@installing,@active)
