INSERT INTO sessions(id,title,cwd,provider,model,protocol,effort,tier,fast,cyber_access,stage,activity_seq,last_assistant_at,created_at,activity_at)
VALUES(@id,@title,@cwd,@provider,@model,@protocol,@effort,@tier,@fast,@cyber_access,'idle',(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions),NULL,@created_at,@activity_at)
