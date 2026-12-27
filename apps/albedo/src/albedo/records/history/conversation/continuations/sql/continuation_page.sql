-- returns: ContinuationRow
-- albedo: binds marker_after:INTEGER, marker_upper:INTEGER
SELECT operation_id, seq,payload,timestamp,turn_id,CAST(rowid AS INTEGER) AS marker_order! FROM continuation_markers WHERE session=@session AND seq>=@lower AND seq<=@upper AND rowid>CAST(@marker_after AS INTEGER) AND rowid<=CAST(@marker_upper AS INTEGER) ORDER BY rowid LIMIT @page_size
