DELETE FROM submission_events WHERE session=@session AND seq>=CAST(@cut AS INTEGER)
