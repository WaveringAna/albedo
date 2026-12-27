SELECT id AS id!, kind FROM operations
WHERE turn_id=@turn_id ORDER BY acceptance_order;
