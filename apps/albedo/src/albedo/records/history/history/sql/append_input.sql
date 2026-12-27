INSERT INTO transcript(session,payload,timestamp,provider,row_class,phase,row_kind,stamped)
VALUES(@session,@payload,@timestamp,@provider,@row_class,@phase,@row_kind,1)
RETURNING seq
