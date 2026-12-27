SELECT seq FROM transcript
WHERE session=@session AND seq>@after ORDER BY seq LIMIT @limit;
