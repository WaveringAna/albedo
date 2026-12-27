INSERT OR IGNORE INTO migrations(name, applied_at)
VALUES ('session_titles', @applied_at);
