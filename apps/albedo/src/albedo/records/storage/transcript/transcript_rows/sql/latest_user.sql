SELECT seq FROM transcript
WHERE session=@session AND seq<=@upper AND row_class IN ('user','image_fit') ORDER BY seq DESC LIMIT 1 OFFSET @offset;
