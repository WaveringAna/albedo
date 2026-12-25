-- returns: ProgressRow
SELECT id, low, high FROM ask_sessions
WHERE session=@session AND profile=@profile AND model=@model
