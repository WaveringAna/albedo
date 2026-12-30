-- albedo: binds after:INTEGER, upper:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB, timestamp:INTEGER?, provider:TEXT?, thought_ms:INTEGER?, phase:TEXT?, stamped:INTEGER
SELECT seq,CAST(body AS BLOB) AS payload!,timestamp,provider,thought_ms,phase,stamped FROM transcript_contents
WHERE session=@session AND seq>@after AND seq<=@upper ORDER BY seq LIMIT @limit;
