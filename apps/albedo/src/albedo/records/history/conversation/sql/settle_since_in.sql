-- albedo: binds seq:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB, row_class:TEXT?
SELECT seq,CAST(body AS BLOB) AS payload!,row_class FROM transcript_contents WHERE session=@session AND seq>=@seq ORDER BY seq
