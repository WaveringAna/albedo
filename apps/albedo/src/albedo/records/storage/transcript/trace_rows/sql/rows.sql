-- albedo: binds after:INTEGER, upper:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB, timestamp:INTEGER?, thought_ms:INTEGER?, phase:TEXT?, row_kind:TEXT?, tool_title:TEXT?, tool_failed:INTEGER, turn_id:TEXT?, produced_by:INTEGER?, first_sent_by:INTEGER?, input_id:TEXT?, display:BLOB?
-- returns: HistoryRow
SELECT t.seq,CAST(t.body AS BLOB) AS payload!,t.timestamp,t.thought_ms,t.phase,t.row_kind,t.tool_title,
COALESCE(t.tool_failed,0) AS tool_failed!,t.turn_id,t.produced_by,t.first_sent_by,
(SELECT e.operation_id FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) AS input_id?,
CAST((SELECT e.payload FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) AS BLOB) AS display?
FROM transcript_contents t
WHERE t.session=@session AND t.seq>@after AND t.seq<=@upper ORDER BY t.seq;
