-- albedo: binds year:INTEGER
INSERT INTO wrapped_seen(year, seen_at) VALUES(@year, @now) ON CONFLICT(year) DO NOTHING;
