INSERT INTO input_turns(id,session,state,started_at)
VALUES (@id,@session,'running',@started_at) ON CONFLICT(id) DO NOTHING;
