-- albedo: binds first:INTEGER, upper:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB
-- returns: PayloadRow
SELECT seq,CAST(body AS BLOB) AS payload! FROM transcript_contents
WHERE session=@session AND seq>=@first AND seq<=@upper AND row_class='image_fit' ORDER BY seq DESC;
