-- returns: RequestRow
SELECT id, session, seq, kind, profile, provider, account, model, started_ms,
  finished_ms AS finished_ms!, outcome, status, error, input_tokens,
  cached_input_tokens, cache_creation_tokens, cache_write_5m_tokens,
  cache_write_1h_tokens, output_tokens, reasoning_tokens, head_hash, inputs, replaced,
  projection_hash, strategy, cache_marks, run_id, input_chain, first_event_ms,
  streamed_events, streamed_thinking_bytes, streamed_output_bytes, first_byte_ms,
  total_tokens, response_id, model_version, trace_id, effort, cost,
  max_output_tokens, output_room
FROM provider_requests
WHERE session = @session AND kind = 'background' AND outcome = 'ok'
  AND id > @after AND head_hash = @head_hash AND inputs = @inputs
ORDER BY id;
