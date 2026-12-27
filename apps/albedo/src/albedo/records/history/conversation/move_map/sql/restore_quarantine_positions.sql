UPDATE transcript_quarantine
SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=-transcript_quarantine.seq)
WHERE session=@session AND seq<0;
