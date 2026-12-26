-- returns: HistoryRow
SELECT t.seq,t.payload,t.timestamp,t.thought_ms,t.phase,t.row_kind,t.tool_title,
COALESCE(t.tool_failed,0) AS tool_failed!,t.turn_id,t.produced_by,t.first_sent_by,
(SELECT e.operation_id FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) AS input_id?,
CAST((SELECT e.payload FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) AS BLOB) AS display?
FROM transcript t
WHERE t.session=@session AND t.seq>@after AND t.seq<=@upper ORDER BY t.seq;
