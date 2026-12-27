SELECT seq,payload,session FROM transcript
WHERE row_class IS NULL ORDER BY seq LIMIT 128;
