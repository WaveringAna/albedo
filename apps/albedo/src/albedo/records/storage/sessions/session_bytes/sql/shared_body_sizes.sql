-- returns: SessionSizeRow
-- The first surviving reference pays for the body. Removing that session
-- moves the charge to the next one, not to every copy.
SELECT t.session AS session?, COALESCE(SUM(octet_length(b.payload)),0) AS bytes
FROM transcript_bodies b JOIN transcript t ON t.seq=(
  SELECT MIN(seq) FROM transcript WHERE payload_id=b.id
) GROUP BY t.session;
