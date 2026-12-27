UPDATE operations
SET committed_seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=operations.committed_seq)
WHERE committed_seq IN (SELECT old_seq FROM transcript_move_map)
