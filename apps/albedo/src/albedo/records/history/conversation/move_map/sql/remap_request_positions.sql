UPDATE provider_requests
SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=provider_requests.seq)
WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)
