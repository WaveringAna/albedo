UPDATE sessions SET title=@title, activity_seq=COALESCE(activity_seq,@last_seq) WHERE id=@id
