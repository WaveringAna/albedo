DELETE FROM session_side_questions WHERE session=@session AND checkpoint>=CAST(@cut AS INTEGER)
