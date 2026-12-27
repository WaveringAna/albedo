-- albedo: binds mime_type:TEXT?, hash:TEXT?, data:BLOB?, width:INTEGER, height:INTEGER, failure:TEXT?, retry_at:INTEGER?, due_before:INTEGER
INSERT INTO image_copies(source, profile, mime_type, hash, data, width, height, failure, retry_at)
VALUES(@source, @profile, @mime_type, @hash, @data, @width, @height, @failure, @retry_at)
ON CONFLICT(source, profile) DO UPDATE SET
  mime_type=excluded.mime_type, hash=excluded.hash, data=excluded.data,
  width=excluded.width, height=excluded.height, failure=excluded.failure, retry_at=excluded.retry_at
WHERE image_copies.retry_at <= @due_before
