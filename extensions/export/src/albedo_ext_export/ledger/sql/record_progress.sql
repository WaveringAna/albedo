UPDATE export_jobs SET progress_done=@done,progress_total=@total WHERE id=@id AND state IN ('failed','cancelled')
