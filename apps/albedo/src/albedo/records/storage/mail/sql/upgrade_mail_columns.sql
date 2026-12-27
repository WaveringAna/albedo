-- albedo: add-columns
ALTER TABLE mail ADD COLUMN delivery_owner TEXT NOT NULL DEFAULT 'mail' CHECK(delivery_owner IN ('mail','input'));
ALTER TABLE mail ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
ALTER TABLE mail ADD COLUMN display TEXT;
ALTER TABLE mail ADD COLUMN payload BLOB;
ALTER TABLE mail ADD COLUMN dropped_at INTEGER;
ALTER TABLE mail ADD COLUMN deliver TEXT NOT NULL DEFAULT 'steer';
ALTER TABLE mail ADD COLUMN key TEXT;
ALTER TABLE mail ADD COLUMN held_until INTEGER;
