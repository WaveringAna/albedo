UPDATE mail SET display=@display,payload=@payload,delivery_owner='mail'
WHERE id=@id;
