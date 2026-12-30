-- albedo: binds traces:TEXT
INSERT OR IGNORE INTO transcript_traces(session,cell_id,payload)
SELECT @branch,key,value FROM json_each(@traces);
