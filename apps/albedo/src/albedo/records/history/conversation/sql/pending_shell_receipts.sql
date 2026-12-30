-- albedo: columns payload:BLOB, timestamp:INTEGER?, stamped:INTEGER
SELECT CAST(t.body AS BLOB) AS payload!,t.timestamp,t.stamped FROM shell_commands c JOIN transcript_contents t ON t.seq=c.history_seq AND t.session=c.session WHERE c.session=? AND c.delivery='pending' AND c.history_seq>0 AND c.status!='running'
