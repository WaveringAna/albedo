SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name='transcript'),0)
