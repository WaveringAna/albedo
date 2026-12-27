SELECT mime_type, hash, CAST(length(data) AS INTEGER) AS bytes?, width, height, failure FROM image_copies WHERE source=@source AND profile=@profile AND (retry_at IS NULL OR retry_at>@now);
