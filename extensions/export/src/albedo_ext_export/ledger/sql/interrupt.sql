UPDATE export_jobs SET state='failed',failure='interrupted',updated_at=@now,revision=revision+1 WHERE state='running'
