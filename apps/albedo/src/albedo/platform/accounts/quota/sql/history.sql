-- albedo: binds page_size:INTEGER
-- returns: SampleRow
SELECT id, account, provider, plan, limit_id, label, used_percent,
       window_label, window_seconds, resets_at, scope, status, used_text, error, observed_at, source
FROM quota_sample WHERE 1 /* albedo: predicates */
ORDER BY id DESC LIMIT @page_size;
