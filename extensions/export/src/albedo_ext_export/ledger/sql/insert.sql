-- albedo: binds now:INTEGER, first:INTEGER, upper:INTEGER, request_upper:INTEGER
INSERT INTO export_jobs(id,session,scope,state,created_at,updated_at,first,upper,request_upper) VALUES(@id,@session,@scope,'running',@now,@now,@first,@upper,@request_upper) ON CONFLICT DO NOTHING
