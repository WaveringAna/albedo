-- returns: ContinuationRow
SELECT operation_id, seq,payload,timestamp,turn_id,CAST(rowid AS INTEGER) AS marker_order! FROM continuation_markers WHERE session=@session AND operation_id=@operation
