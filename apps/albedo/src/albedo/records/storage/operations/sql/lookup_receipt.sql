SELECT id AS id!, fingerprint, kind, target, status, http_status,
  response, created_at, delivery, blocking_reason, committed_seq,
  client_id, rejection_code, rejection_detail
FROM operations WHERE id = @id;
