INSERT INTO shell_command_output(session,id,offset,content)
SELECT CAST(@branch AS TEXT),o.id,o.offset,o.content
FROM shell_command_output o
JOIN shell_commands c ON c.session=o.session AND c.id=o.id
WHERE c.session=CAST(@source AS TEXT) AND c.history_seq=CAST(@old_position AS INTEGER);
