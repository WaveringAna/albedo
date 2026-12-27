  SELECT rowid FROM transcript_text WHERE transcript_text MATCH (@query || '')
  UNION ALL
  SELECT seq FROM transcript_text_pending
