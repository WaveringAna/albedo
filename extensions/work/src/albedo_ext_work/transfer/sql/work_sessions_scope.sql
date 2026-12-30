-- albedo: fragment
work_id IN (SELECT id FROM work WHERE cwd IN (SELECT path FROM transfer_workspace))
