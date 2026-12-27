DELETE FROM moves WHERE session=@session AND state IN ('active','failed')
