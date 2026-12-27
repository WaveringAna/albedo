SELECT id, role FROM transfers
WHERE state IN (@staging_state, @ready_state, @exported_state) AND updated_at < @cutoff;
