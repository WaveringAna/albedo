SELECT CAST(MIN(seq) AS INTEGER) AS first?, CAST(MAX(seq) AS INTEGER) AS last? FROM transcript
WHERE session=@session AND seq<@before;
