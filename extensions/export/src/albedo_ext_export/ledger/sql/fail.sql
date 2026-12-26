-- albedo: binds failure:TEXT, now:INTEGER
UPDATE export_jobs SET state='failed',failure=@failure,disk_needed=@disk_needed,disk_free=@disk_free,updated_at=@now,revision=revision+1 WHERE id=@id AND state='running'
