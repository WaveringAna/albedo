-- albedo: binds seq:INTEGER, table_name:TEXT
INSERT INTO sqlite_sequence(name, seq)
SELECT @table_name, @seq
WHERE @seq > 0
  AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = @table_name);
