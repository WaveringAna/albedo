SELECT CAST(body AS BLOB) AS payload!, row_kind FROM transcript_contents WHERE session=@session ORDER BY seq
