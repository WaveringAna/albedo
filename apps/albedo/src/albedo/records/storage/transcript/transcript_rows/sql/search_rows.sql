-- albedo: binds before:INTEGER, limit:INTEGER
SELECT t.session, t.seq
FROM (
  SELECT rowid AS seq FROM transcript_text
  WHERE transcript_text MATCH (@query || '') AND rowid <= @before
  UNION ALL
  SELECT seq FROM transcript_text_pending WHERE seq <= @before
  ORDER BY seq DESC LIMIT @limit
) AS hits CROSS JOIN transcript t ON t.seq = hits.seq
ORDER BY hits.seq DESC;
