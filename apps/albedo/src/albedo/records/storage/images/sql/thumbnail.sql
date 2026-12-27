SELECT mime_type, data FROM image_thumbnails
WHERE hash=@hash AND edge=@edge;
