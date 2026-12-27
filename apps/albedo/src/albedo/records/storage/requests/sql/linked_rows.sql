WITH asked AS MATERIALIZED (
  SELECT produced_by, first_sent_by FROM transcript
  WHERE session = @session AND seq IN (SELECT value FROM json_each(CAST(@seqs AS TEXT)))
)
SELECT seq, produced_by, first_sent_by FROM transcript
WHERE session = @session AND (
  produced_by IN (SELECT produced_by FROM asked)
  OR first_sent_by IN (
    SELECT first_sent_by FROM asked
    UNION ALL
    SELECT produced_by FROM asked
  )
)
ORDER BY seq;
