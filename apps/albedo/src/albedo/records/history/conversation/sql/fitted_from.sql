SELECT CAST(EXISTS(
  SELECT 1 FROM transcript
  WHERE session = @session AND seq >= @first AND row_class = 'image_fit'
) AS INTEGER) AS fitted!;
