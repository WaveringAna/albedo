UPDATE export_jobs SET state='ready',updated_at=@now,revision=revision+1 WHERE id=@id AND state='review' AND revision=@revision RETURNING id AS id!
