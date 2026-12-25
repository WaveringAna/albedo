UPDATE ask_sessions SET low=@low, high=@high
WHERE id=@id AND low=@was_low AND high=@was_high
RETURNING id
