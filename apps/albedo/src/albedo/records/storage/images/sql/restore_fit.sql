UPDATE transcript SET payload=@payload,raw_bytes=@raw_bytes,row_class='user',row_kind=@row_kind
WHERE seq=@seq;
