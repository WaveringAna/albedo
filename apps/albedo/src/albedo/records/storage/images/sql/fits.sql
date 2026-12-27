-- returns: ImagePayloadRow
SELECT seq,payload FROM transcript
WHERE session=@session AND row_class='image_fit';
