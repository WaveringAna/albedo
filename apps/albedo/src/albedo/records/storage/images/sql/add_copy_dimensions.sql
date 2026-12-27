-- albedo: add-columns
ALTER TABLE image_copies ADD COLUMN width INTEGER NOT NULL DEFAULT 0;
ALTER TABLE image_copies ADD COLUMN height INTEGER NOT NULL DEFAULT 0;
