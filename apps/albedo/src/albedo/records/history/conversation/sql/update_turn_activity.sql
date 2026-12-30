-- albedo: binds title:TEXT?, activity_at:INTEGER?
UPDATE sessions SET stage=@stage, title=CASE WHEN title_by_model=1 THEN title ELSE COALESCE(@title,title) END,
activity_at=COALESCE(@activity_at,activity_at),activity_seq=(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions),
last_assistant_at=CASE WHEN CAST(@advance AS INTEGER)=1 THEN unixepoch() ELSE last_assistant_at END WHERE id=@id
