INSERT INTO transcript(session,payload,raw_bytes,timestamp,provider,row_class,phase,row_kind,stamped)
VALUES(@session,@payload,@raw_bytes,@timestamp,@provider,@row_class,@phase,@row_kind,1)
RETURNING seq
