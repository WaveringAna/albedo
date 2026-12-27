SELECT data
FROM images
WHERE hash=@hash AND typeof(data)='blob';
