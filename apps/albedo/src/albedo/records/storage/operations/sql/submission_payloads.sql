SELECT payload FROM submission_events
WHERE session=@session AND seq=@seq;
