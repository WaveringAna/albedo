-- albedo: binds upper:INTEGER, boundary:INTEGER
-- albedo: columns seq:INTEGER, payload:BLOB, timestamp:INTEGER?, provider:TEXT?, thought_ms:INTEGER?, phase:TEXT?, stamped:INTEGER, turn_id:TEXT?, input_id:TEXT?, display:BLOB?, row_kind:TEXT?, speaker_metadata:TEXT?
-- returns: RangeEntryRow
SELECT t.seq,CAST(t.body AS BLOB) AS payload!,t.timestamp,t.provider,t.thought_ms,t.phase,t.stamped,t.turn_id,
  s.operation_id AS input_id?,
  s.payload AS display?,
  row_kind,
-- albedo: include persona_metadata.sql.inc
FROM transcript_contents t LEFT JOIN submission_events s ON s.rowid=(SELECT e.rowid FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1)
WHERE t.session=@session AND t.seq<=@upper AND t.seq<@boundary ORDER BY t.seq DESC LIMIT @page_size
