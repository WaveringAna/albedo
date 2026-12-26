SELECT seq FROM transcript
WHERE session=@session AND seq<=@upper AND row_class='user' ORDER BY seq DESC LIMIT 1;
