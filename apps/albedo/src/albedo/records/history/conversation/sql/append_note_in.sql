INSERT INTO transcript(session,payload,raw_bytes,timestamp,provider,row_class,row_kind,stamped) VALUES(?,?,?,?,?,'user',?,1)
RETURNING seq;
