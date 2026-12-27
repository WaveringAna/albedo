UPDATE submission_events SET payload=@payload
WHERE session=@session AND seq=@seq;
