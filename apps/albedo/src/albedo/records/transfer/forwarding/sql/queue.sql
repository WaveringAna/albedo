INSERT OR IGNORE INTO mail_outbox(id,recipient,sender,sender_name,kind,body,created_at,peer,host,direction) VALUES(?,?,?,?,?,?,?,?,?,?)
