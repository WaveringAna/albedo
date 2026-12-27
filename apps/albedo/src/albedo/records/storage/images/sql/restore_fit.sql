UPDATE transcript SET payload=@payload,row_class='user',row_kind=@row_kind
WHERE seq=@seq;
