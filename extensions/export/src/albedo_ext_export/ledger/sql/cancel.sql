UPDATE export_jobs SET state='cancelled',updated_at=@now,revision=revision+1 WHERE id=@id AND state IN ('running','review','ready')
