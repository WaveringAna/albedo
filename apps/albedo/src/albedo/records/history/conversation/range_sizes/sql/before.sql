-- returns: RangeSizeRow
SELECT seq, CAST(COALESCE(raw_bytes,length(payload))+COALESCE((SELECT length(payload) FROM submission_events WHERE session=transcript.session AND seq=transcript.seq LIMIT 1),0) AS INTEGER) AS bytes!
FROM transcript WHERE session=@session AND seq<=@upper AND seq<@boundary ORDER BY seq DESC LIMIT @page_size
