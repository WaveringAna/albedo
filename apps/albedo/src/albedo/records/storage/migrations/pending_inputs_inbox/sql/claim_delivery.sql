UPDATE mail SET delivery_owner = 'mail' WHERE delivery_owner = 'input' AND (@scope = '' OR recipient IN (SELECT value FROM json_each(NULLIF(@scope, ''))));
