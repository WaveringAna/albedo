-- albedo: binds marker_after:INTEGER, marker_upper:INTEGER, limit:INTEGER
SELECT CAST(rowid AS INTEGER) AS marker_order!, CAST(length(payload) AS INTEGER) AS bytes! FROM continuation_markers WHERE session=@session AND seq>=@lower AND seq<=@upper AND rowid>CAST(@marker_after AS INTEGER) AND rowid<=CAST(@marker_upper AS INTEGER) ORDER BY rowid LIMIT @limit
