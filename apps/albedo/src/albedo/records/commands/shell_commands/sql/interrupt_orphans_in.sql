UPDATE shell_commands SET status='interrupted',error='session owner stopped before command completion' WHERE session=? AND status='running'
