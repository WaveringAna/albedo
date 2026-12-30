-- albedo: add-columns
ALTER TABLE session_family ADD COLUMN verifier TEXT NOT NULL DEFAULT '';
ALTER TABLE session_family ADD COLUMN handoff_pending INTEGER NOT NULL DEFAULT 0 CHECK(handoff_pending IN (0,1));
