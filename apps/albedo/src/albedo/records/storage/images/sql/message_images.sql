-- returns: ImagePayloadRow
SELECT seq,payload FROM transcript
WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0 AND row_class IS NOT 'image_fit' ORDER BY seq;
