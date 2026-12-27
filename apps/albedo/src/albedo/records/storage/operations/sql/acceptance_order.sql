SELECT CAST(COALESCE(acceptance_order, 0) AS INTEGER) AS acceptance_order!
FROM operations WHERE id = @id;
