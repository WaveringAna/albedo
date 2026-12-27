-- albedo: binds limit:INTEGER
SELECT t.seq
FROM transcript_text CROSS JOIN transcript t ON t.seq = transcript_text.rowid
WHERE transcript_text MATCH (@query || '') AND t.session = @session
  AND transcript_text.rowid BETWEEN
    (SELECT min(seq) FROM transcript WHERE session = @session) AND
    (SELECT max(seq) FROM transcript WHERE session = @session)
ORDER BY t.seq DESC LIMIT @limit;
