SELECT EXISTS(SELECT 1 FROM input_turns WHERE session=? AND state='running')
