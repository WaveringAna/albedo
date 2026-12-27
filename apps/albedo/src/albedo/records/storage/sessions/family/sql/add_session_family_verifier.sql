-- albedo: add-columns
ALTER TABLE session_family ADD COLUMN verifier TEXT NOT NULL DEFAULT '';
