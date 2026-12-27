DELETE FROM pending_inputs WHERE (@scope = '' OR session IN (SELECT value FROM json_each(NULLIF(@scope, ''))));
