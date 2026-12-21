-- albedo: add-columns
ALTER TABLE sessions ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1));
ALTER TABLE sessions ADD COLUMN pin_order INTEGER;
ALTER TABLE sessions ADD COLUMN archived INTEGER NOT NULL DEFAULT 0 CHECK(archived IN (0,1));
ALTER TABLE sessions ADD COLUMN opens INTEGER NOT NULL DEFAULT 0 CHECK(opens >= 0);
ALTER TABLE sessions ADD COLUMN cyber_access TEXT CHECK(cyber_access IS NULL OR cyber_access = 'daybreak_blue');
ALTER TABLE sessions ADD COLUMN live_output TEXT CHECK(live_output IS NULL OR live_output IN ('stream','capped','off'));
ALTER TABLE sessions ADD COLUMN tier TEXT;
