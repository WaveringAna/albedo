-- albedo: binds position:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB, row_kind:TEXT?, calls_indexed:INTEGER
-- returns: TranscriptRow
SELECT seq,CAST(body AS BLOB) AS payload!,row_kind,calls_indexed FROM transcript_contents WHERE session=@session AND seq=@position AND row_class='user'
