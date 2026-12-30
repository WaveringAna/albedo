-- albedo: binds position:INTEGER
UPDATE cells SET source='', source_frame=@frame WHERE rowid = (@position + 0)
