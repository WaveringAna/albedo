-- albedo: binds boundary:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB, turn_id:TEXT?
-- returns: ScanRow
SELECT seq,CAST(body AS BLOB) AS payload!,turn_id FROM transcript_contents
WHERE session=@session AND seq<@boundary AND (row_class IS NULL OR row_class='other')
ORDER BY seq DESC LIMIT @page_size
