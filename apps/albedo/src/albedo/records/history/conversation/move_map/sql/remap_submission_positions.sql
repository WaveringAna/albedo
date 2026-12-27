UPDATE submission_events
SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=submission_events.seq)
WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)
