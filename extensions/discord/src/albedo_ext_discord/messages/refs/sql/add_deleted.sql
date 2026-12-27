-- albedo: add-columns
ALTER TABLE discord_message_refs ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0,1));
