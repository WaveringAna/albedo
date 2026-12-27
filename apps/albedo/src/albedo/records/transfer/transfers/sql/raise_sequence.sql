-- albedo: binds seq:INTEGER, table_name:TEXT
UPDATE sqlite_sequence
SET seq = @seq
WHERE name = @table_name AND seq < @seq;
