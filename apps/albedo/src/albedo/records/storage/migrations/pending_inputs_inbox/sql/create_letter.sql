INSERT INTO mail(id, recipient, sender_name, kind, body, created_at, display, payload, deliver)
VALUES (@id, @session, 'you', @kind, @body, @accepted_at, @display, @payload, @delivery);
