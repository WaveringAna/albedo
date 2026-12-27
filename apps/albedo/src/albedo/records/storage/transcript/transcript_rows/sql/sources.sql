SELECT seq,payload,timestamp,provider,thought_ms,phase,stamped FROM transcript
WHERE session=@session AND seq>@after AND seq<=@upper ORDER BY seq LIMIT @limit;
