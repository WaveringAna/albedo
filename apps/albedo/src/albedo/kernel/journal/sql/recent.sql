-- returns: CellRow
-- albedo: columns id:TEXT, session:TEXT, source:TEXT, source_frame:BLOB?, payload:BLOB?, started:INTEGER, parent:TEXT?, output_hash:BLOB?, output_row:BLOB?
-- albedo: include cell_row.sql.inc
WHERE session = @session ORDER BY rowid DESC LIMIT @limit;
