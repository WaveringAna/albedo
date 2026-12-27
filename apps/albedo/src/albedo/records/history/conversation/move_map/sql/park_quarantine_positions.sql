UPDATE transcript_quarantine SET seq=-seq WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)
