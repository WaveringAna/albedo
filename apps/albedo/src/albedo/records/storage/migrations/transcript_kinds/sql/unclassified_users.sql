SELECT seq,payload FROM transcript
WHERE row_class='user' AND row_kind IS NULL ORDER BY seq LIMIT 128;
