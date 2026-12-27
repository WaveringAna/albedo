DELETE FROM transcript WHERE session=@session AND seq>=CAST(@cut AS INTEGER)
