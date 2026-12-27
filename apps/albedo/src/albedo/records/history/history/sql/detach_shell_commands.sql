UPDATE shell_commands SET history_seq=0,delivery='detached' WHERE session=@session AND history_seq>=CAST(@cut AS INTEGER)
