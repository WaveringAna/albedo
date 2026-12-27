DELETE FROM transcript_quarantine WHERE session=@session AND seq>=CAST(@cut AS INTEGER)
