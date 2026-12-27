SELECT id AS id! FROM moves WHERE session=@session AND state NOT IN (@active,@failed)
