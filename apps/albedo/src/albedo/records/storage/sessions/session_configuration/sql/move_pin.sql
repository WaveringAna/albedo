SELECT id AS pin!, COALESCE(pin_order,-1) AS row_order! FROM sessions WHERE pinned=1 ORDER BY pin_order,id
