SELECT payload FROM transcript
WHERE session=@session AND seq=@seq AND row_class='user';
