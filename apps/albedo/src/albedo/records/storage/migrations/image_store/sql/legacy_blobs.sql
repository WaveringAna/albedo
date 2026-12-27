SELECT hash AS hash!, CAST(data AS TEXT) AS data!
FROM images WHERE typeof(data) = 'text'
LIMIT @limit;
