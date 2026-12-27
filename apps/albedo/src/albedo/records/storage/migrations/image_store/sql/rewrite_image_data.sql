UPDATE images SET data=@data
WHERE hash=@hash AND typeof(data)='text';
