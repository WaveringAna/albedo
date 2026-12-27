INSERT INTO session_extensions(session,name,enabled) SELECT @branch,name,enabled FROM session_extensions WHERE session=@source
