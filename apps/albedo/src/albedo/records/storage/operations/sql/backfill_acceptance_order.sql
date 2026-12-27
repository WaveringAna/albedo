UPDATE operations
SET acceptance_order = (SELECT seq FROM pending_inputs WHERE operation_id = operations.id)
WHERE acceptance_order IS NULL AND id IN (SELECT operation_id FROM pending_inputs);
