INSERT INTO sessions(id,title,cwd,provider,model,protocol,fast,cyber_access,activity_seq,last_assistant_at,effort,tier,created_at,activity_at)
VALUES(@id,@title,@cwd,@provider,@model,@protocol,@fast,@cyber_access,(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions),@last_assistant_at,@effort,@tier,@created_at,@activity_at)
