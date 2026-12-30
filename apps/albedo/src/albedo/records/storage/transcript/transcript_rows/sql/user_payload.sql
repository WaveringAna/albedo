-- albedo: binds seq:INTEGER
SELECT CAST(body AS BLOB) AS payload! FROM transcript_contents
WHERE session=@session AND seq=@seq AND row_class='user';
