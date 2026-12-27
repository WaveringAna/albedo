-- returns: SizeRow
SELECT seq,CAST(length(payload) AS INTEGER) AS bytes! FROM transcript
WHERE session=@session AND seq>@after AND seq<=@upper ORDER BY seq LIMIT @limit;
