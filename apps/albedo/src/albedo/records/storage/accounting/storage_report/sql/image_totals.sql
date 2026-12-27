SELECT CAST(COALESCE(SUM(octet_length(data)),0) AS INTEGER) AS bytes!, COUNT(*) AS image_count FROM images;
