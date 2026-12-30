-- albedo: binds row_id:INTEGER
UPDATE snapcompact_frames SET data = '', png = @png WHERE rowid = (@row_id + 0);
