-- albedo: binds checkpoint:INTEGER
INSERT INTO transcript(session,payload,payload_id,raw_bytes,timestamp,provider,thought_ms,row_class,turn_id,phase,row_kind,stamped,calls_indexed,summary_indexed)
SELECT @branch,payload,payload_id,raw_bytes,timestamp,COALESCE((
  SELECT r.to_name FROM session_profile_renames r
  WHERE r.session=t.session AND r.from_name=t.provider AND t.seq<=r.through_seq
  ORDER BY r.through_seq LIMIT 1
),provider),thought_ms,row_class,turn_id,phase,row_kind,stamped,1,1
FROM transcript t WHERE session=@source AND seq<=@checkpoint ORDER BY seq;
