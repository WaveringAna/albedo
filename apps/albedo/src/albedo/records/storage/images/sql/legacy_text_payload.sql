SELECT CAST(data AS TEXT) AS data!
FROM images
WHERE hash=@hash AND typeof(data)='text';
