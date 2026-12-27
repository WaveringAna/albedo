-- returns: PayloadRow
SELECT seq,payload FROM transcript
WHERE session=@session ORDER BY seq DESC LIMIT @limit;
