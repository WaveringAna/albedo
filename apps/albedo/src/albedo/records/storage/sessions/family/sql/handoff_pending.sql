SELECT session AS session! FROM session_family
WHERE session = @session AND handoff_pending = 1;
