-- albedo: binds row_id:INTEGER
UPDATE snapcompact_archive SET text = '', packed = @packed WHERE rowid = (@row_id + 0);
