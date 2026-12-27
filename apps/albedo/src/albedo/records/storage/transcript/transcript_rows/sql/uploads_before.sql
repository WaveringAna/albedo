SELECT seq FROM transcript
WHERE session = @session AND row_class = 'user' AND instr(payload, CAST('user_image' AS BLOB)) > 0 AND seq < @before
ORDER BY seq DESC LIMIT @limit;
