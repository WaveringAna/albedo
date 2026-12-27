SELECT cell_id,payload FROM transcript_traces WHERE session=@session AND cell_id IN (SELECT value FROM json_each(@cell_ids))
