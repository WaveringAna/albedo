SELECT CAST(MAX(seq) AS INTEGER) AS latest? FROM transcript
WHERE session=@session AND seq<=@upper AND row_class IN ('user','image_fit');
