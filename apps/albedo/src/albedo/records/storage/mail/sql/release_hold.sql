UPDATE mail SET held_until = NULL WHERE id = @id AND recipient = @recipient;
