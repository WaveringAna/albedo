UPDATE session_family SET handoff_pending = 0
WHERE session = @session AND handoff_pending = 1 AND closed_at IS NULL
RETURNING session AS session!;
