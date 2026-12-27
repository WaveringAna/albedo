INSERT INTO quota_sample(
  account, provider, plan, limit_id, label, used_percent, window_label,
  window_seconds, resets_at, scope, status, error, observed_at, source
)
VALUES (
  @account, @provider, @plan, @limit_id, @label, @used_percent, @window_label,
  @window_seconds, @resets_at, @scope, @status, @error, @observed_at, 'poll'
);
