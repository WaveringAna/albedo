-- returns: PayloadRow
SELECT seq,payload FROM transcript
WHERE session=@session AND seq>=@first AND seq<=@upper AND row_class='image_fit' ORDER BY seq DESC;
