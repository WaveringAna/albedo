INSERT INTO transcript(session,payload,timestamp,provider,row_class,row_kind,stamped) VALUES(?,?,?,?,'user',?,1)
RETURNING seq;
