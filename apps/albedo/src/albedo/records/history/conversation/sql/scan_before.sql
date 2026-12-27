-- returns: ScanRow
SELECT seq,payload,turn_id FROM transcript
WHERE session=@session AND seq<@boundary AND (row_class IS NULL OR row_class='other')
ORDER BY seq DESC LIMIT @page_size
