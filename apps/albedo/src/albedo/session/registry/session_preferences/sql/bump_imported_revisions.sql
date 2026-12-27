UPDATE sessions SET config_revision=config_revision+1 WHERE pinned=1 OR archived=1 OR EXISTS(SELECT 1 FROM session_selection WHERE session=sessions.id)
