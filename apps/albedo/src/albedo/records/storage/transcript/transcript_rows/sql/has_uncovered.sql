SELECT CAST(EXISTS(SELECT 1 FROM transcript
WHERE session=@session AND seq>@after AND seq<=@upper) AS INTEGER) AS uncovered;
