-- albedo: columns seq:INTEGER, payload:BLOB, row_kind:TEXT?, calls_indexed:INTEGER
-- returns: TranscriptRow
-- albedo: binds after:INTEGER, position:INTEGER, limit:INTEGER
SELECT seq,CAST(body AS BLOB) AS payload!,row_kind,calls_indexed FROM transcript_contents
WHERE session=@session AND seq>@after AND seq<=@position ORDER BY seq LIMIT @limit;
