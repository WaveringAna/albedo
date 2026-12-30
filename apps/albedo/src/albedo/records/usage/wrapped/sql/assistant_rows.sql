-- albedo: binds since:INTEGER, until:INTEGER, after:INTEGER, last:INTEGER
-- returns: TextRow
-- albedo: columns seq:INTEGER, payload:BLOB?
-- Tool results never hold assistant text. An uncompressed one starts with the
-- `tool_output` tag (transcript_codec), so it is skipped undecoded.
SELECT t.seq, CASE WHEN t.row_class = 'other' AND t.timestamp >= @since AND t.timestamp < @until
                    AND t.timestamp >= COALESCE(s.created_at, 0)
                    AND (t.raw_bytes IS NOT NULL
                      OR instr(substr(t.payload, 1, 32), CAST('tool_output' AS BLOB)) = 0)
                   THEN t.body END AS payload
FROM transcript_contents t JOIN sessions s ON s.id = t.session
WHERE t.seq > @after AND t.seq <= @last
ORDER BY t.seq
LIMIT @limit;
