UPDATE transcript SET payload_id=NULL,payload=@payload,raw_bytes=@raw_bytes WHERE seq=@seq;
