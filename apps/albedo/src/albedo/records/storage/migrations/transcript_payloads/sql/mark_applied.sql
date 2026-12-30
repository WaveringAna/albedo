INSERT OR IGNORE INTO migrations(name, applied_at)
VALUES ('transcript_payloads', @applied_at);
