-- albedo: binds max_inline_bytes:INTEGER
SELECT CAST(wanted.position AS INTEGER) AS result_position!, c.call_id, c.name,
  c.seq AS call_position!, c.arguments_bytes, c.call_index,
  CAST(body.body AS BLOB) AS payload?,
  r.progress_call_id AS progress_call_id?, r.tool_title AS tool_title?, COALESCE(r.tool_failed,0) AS failed!,
  t.timestamp AS started_at?
FROM (
  SELECT json_extract(value,'$[0]') AS position, json_extract(value,'$[1]') AS call_id FROM json_each(@wanted)
) wanted
LEFT JOIN transcript r ON r.seq=wanted.position
JOIN transcript_calls c ON c.session=@session AND c.call_id=wanted.call_id
  AND c.seq=(SELECT MAX(seq) FROM transcript_calls WHERE session=c.session AND call_id=c.call_id AND seq<wanted.position)
JOIN transcript t ON t.seq=c.seq
LEFT JOIN transcript_contents body ON body.seq=t.seq AND COALESCE(t.raw_bytes,length(t.payload))<=@max_inline_bytes
ORDER BY wanted.position
