UPDATE sessions SET input_order = input_order + 1 WHERE id = @session RETURNING input_order AS input_order!;
