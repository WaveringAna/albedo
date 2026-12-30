-- returns: SizeRow
SELECT seq,CAST(COALESCE(raw_bytes,length(payload)) AS INTEGER) AS bytes! FROM transcript
WHERE session=@session AND seq>@after AND seq<=@upper ORDER BY seq LIMIT @limit;
