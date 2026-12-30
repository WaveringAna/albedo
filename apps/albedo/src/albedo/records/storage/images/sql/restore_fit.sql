UPDATE transcript SET payload_id=NULL,payload=@payload,raw_bytes=@raw_bytes,row_class='user',row_kind=@row_kind
WHERE seq=@seq;
