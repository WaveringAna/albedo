SELECT id AS id! FROM input_turns
WHERE session=@session AND state='running';
