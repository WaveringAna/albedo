SELECT DISTINCT m.old_seq,m.new_seq
FROM shell_commands c JOIN transcript_move_map m ON m.old_seq=c.history_seq
WHERE c.session=@source;
