SELECT CAST(EXISTS(
  SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'provider_requests_usage'
) AS INTEGER) AS installed!;
