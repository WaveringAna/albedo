DELETE FROM transcript_calls WHERE session=@session AND seq>=CAST(@cut AS INTEGER)
