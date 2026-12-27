CREATE INDEX IF NOT EXISTS transcript_uploads ON transcript(session,seq) WHERE row_class='user' AND instr(payload,CAST('user_image' AS BLOB))>0;
