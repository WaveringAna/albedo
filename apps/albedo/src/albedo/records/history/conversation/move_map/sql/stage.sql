-- albedo: binds moves:TEXT
INSERT OR IGNORE INTO transcript_move_map(old_seq,new_seq)
SELECT json_extract(value,'$[0]'),json_extract(value,'$[1]')
FROM json_each(@moves) ORDER BY key;
