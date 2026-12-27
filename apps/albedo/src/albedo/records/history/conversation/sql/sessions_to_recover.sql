SELECT id AS id!, COALESCE(title,'') AS saved_title!, COALESCE(activity_seq,-1) AS saved_activity! FROM sessions WHERE activity_seq IS NULL OR title IS NULL OR title=''
