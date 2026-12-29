-- returns: SampleRow
SELECT s.id, s.account, s.provider, s.plan, s.limit_id, s.label, s.used_percent,
       s.window_label, s.window_seconds, s.resets_at, s.scope, s.status, s.used_text,
       s.error, s.observed_at, s.source
FROM quota_sample s
WHERE s.id IN (SELECT MAX(id) FROM quota_sample GROUP BY account, provider, limit_id)
  AND NOT (s.limit_id = '' AND EXISTS (SELECT 1 FROM quota_sample r
             WHERE r.account = s.account AND r.provider = s.provider
               AND r.limit_id <> '' AND r.id > s.id))
ORDER BY s.account, s.provider, s.limit_id;
