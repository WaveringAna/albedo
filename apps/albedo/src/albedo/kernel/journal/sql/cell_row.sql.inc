SELECT id AS id!, session AS session!, source, source_frame, payload, started, parent,
       output_hash, COALESCE(output_copy, (
         SELECT t.body FROM transcript_contents t
         WHERE t.seq=c.output_seq AND t.session=c.session
       )) AS output_row
FROM cells c
