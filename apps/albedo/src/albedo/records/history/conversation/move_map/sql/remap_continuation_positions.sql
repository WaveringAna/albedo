UPDATE continuation_markers
SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=continuation_markers.seq)
WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)
