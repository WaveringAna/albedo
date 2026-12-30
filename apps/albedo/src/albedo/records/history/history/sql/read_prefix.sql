-- returns: TranscriptRow
-- albedo: binds limit:INTEGER
SELECT seq,payload,row_kind,calls_indexed FROM transcript
WHERE session=@session AND seq>@after AND seq<=@position ORDER BY seq LIMIT @limit;
