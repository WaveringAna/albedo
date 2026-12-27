UPDATE shell_commands SET delivery='delivered' WHERE session=? AND id=? AND delivery='pending' AND history_seq>0 AND status!='running'
