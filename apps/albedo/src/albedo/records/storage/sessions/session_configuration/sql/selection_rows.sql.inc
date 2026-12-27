SELECT kind,candidate,preference_key,enabled FROM session_selection WHERE session=@session
UNION ALL SELECT 'extensions',name,name,enabled FROM session_extensions WHERE session=@session
