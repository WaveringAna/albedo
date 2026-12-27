SELECT CAST(COUNT(*) AS INTEGER) AS count FROM transcript
WHERE session=@session AND seq>@after AND seq<=@upper AND row_class IN ('user','image_fit');
