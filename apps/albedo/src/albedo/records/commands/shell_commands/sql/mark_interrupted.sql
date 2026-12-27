UPDATE shell_commands SET status='interrupted',error='daemon stopped before command completion' WHERE status='running';
