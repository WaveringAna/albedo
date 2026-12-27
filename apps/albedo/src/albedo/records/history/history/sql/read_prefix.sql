-- returns: TranscriptRow
SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=@session AND seq<=@position ORDER BY seq
