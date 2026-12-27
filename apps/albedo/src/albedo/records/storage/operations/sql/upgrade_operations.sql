-- albedo: add-columns
ALTER TABLE operations ADD COLUMN acceptance_order INTEGER;
ALTER TABLE operations ADD COLUMN turn_id TEXT;
ALTER TABLE operations ADD COLUMN client_id TEXT;
ALTER TABLE operations ADD COLUMN rejection_code TEXT;
ALTER TABLE operations ADD COLUMN rejection_detail TEXT;
