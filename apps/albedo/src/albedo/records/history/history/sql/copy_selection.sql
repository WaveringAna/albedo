INSERT INTO session_selection(session,kind,candidate,preference_key,enabled) SELECT ?,kind,candidate,preference_key,enabled FROM session_selection WHERE session=?
