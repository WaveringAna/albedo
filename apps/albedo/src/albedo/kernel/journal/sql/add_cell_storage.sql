-- albedo: add-columns
ALTER TABLE cells ADD COLUMN source_frame BLOB;
ALTER TABLE cells ADD COLUMN output_seq INTEGER;
ALTER TABLE cells ADD COLUMN output_copy BLOB;
ALTER TABLE cells ADD COLUMN output_hash BLOB;
