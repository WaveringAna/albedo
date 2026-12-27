UPDATE mail SET dropped_at=@dropped_at,payload=NULL
WHERE id=@id AND delivered_at IS NULL AND dropped_at IS NULL;
