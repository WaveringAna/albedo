-- albedo: binds session:TEXT
DELETE FROM ask_places
WHERE ask_session=(SELECT id FROM ask_sessions WHERE session=@session) AND seq>@seq
