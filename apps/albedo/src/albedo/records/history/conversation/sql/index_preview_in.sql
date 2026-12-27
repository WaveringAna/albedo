-- albedo: binds preview_truncated:INTEGER, position:INTEGER, session:TEXT
UPDATE sessions SET preview_text=@preview_text,preview_truncated=@preview_truncated,preview_position=@position WHERE id=@session AND preview_position<@position
