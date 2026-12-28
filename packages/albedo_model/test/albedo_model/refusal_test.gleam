// Each wire's error vocabulary maps onto the refusals rotation and retries
// decide on; a fake provider in E2E speaks only one dialect at a time.
import albedo_model.{Refused} as types
import albedo_model/refusal
import gleam/option.{None, Some}

pub fn openai_quota_is_a_lasting_limit_test() -> Nil {
  let body =
    "{\"error\":{\"type\":\"insufficient_quota\",\"message\":\"You exceeded your current quota\"}}"
  assert refusal.openai(429, body)
    == Refused(
      types.RateLimited(types.RateLimit(Some(types.Lasting), None, None)),
      Some(429),
      "You exceeded your current quota",
    )
}

pub fn openai_unnamed_429_leaves_the_limit_unattributed_test() -> Nil {
  assert refusal.openai(429, "slow down")
    == Refused(
      types.RateLimited(types.RateLimit(None, None, None)),
      Some(429),
      "slow down",
    )
}

pub fn gateway_numeric_codes_read_as_names_test() -> Nil {
  let body =
    "{\"error\":{\"code\":\"Throttling.AllocationQuota\",\"message\":\"Account billing exhausted.\"}}"
  let assert Refused(types.RateLimited(limit), _, _) = refusal.openai(429, body)
  assert limit.limit == Some(types.Lasting)
  let numeric = "{\"error\":{\"code\":500,\"message\":\"boom\"}}"
  assert refusal.openai(500, numeric)
    == Refused(types.Failed, Some(500), "boom")
}

pub fn an_openai_server_error_can_be_retried_even_on_http_500_test() -> Nil {
  let body = "{\"error\":{\"type\":\"server_error\",\"message\":\"retry\"}}"
  let assert Refused(types.Unavailable, Some(500), _) =
    refusal.openai(500, body)
  let assert Refused(types.Unavailable, Some(503), _) =
    refusal.openai(503, body)
  let assert Refused(types.CredentialRejected, Some(401), _) =
    refusal.openai(401, body)
  let specific =
    "{\"error\":{\"type\":\"server_error\",\"code\":\"context_length_exceeded\"}}"
  let assert Refused(types.ContextTooLong, _, _) = refusal.openai(500, specific)
  Nil
}

pub fn openai_unknown_error_names_survive_without_the_body_test() -> Nil {
  let body =
    "{\"error\":{\"type\":\"speech_error\",\"code\":\"not_ready\",\"message\":\"offline\",\"param\":\"secret\"}}"
  assert refusal.openai(500, body)
    == Refused(types.Failed, Some(500), "[speech_error, not_ready] offline")
}

pub fn openai_shows_the_body_when_the_backend_uses_its_own_shape_test() -> Nil {
  let body = "{\"detail\":\"Unsupported parameter: x\"}"
  assert refusal.openai(400, body) == Refused(types.Rejected, Some(400), body)
}

pub fn statuses_alone_keep_their_retry_meaning_test() -> Nil {
  assert refusal.by_status(503) == types.Unavailable
  assert refusal.by_status(529) == types.Unavailable
  assert refusal.by_status(500) == types.Failed
  assert refusal.by_status(401) == types.CredentialRejected
  assert refusal.by_status(400) == types.Rejected
}

pub fn openai_context_length_message_classifies_as_too_long_test() -> Nil {
  let deepseek =
    "{\"error\":{\"message\":\"This model's maximum context length is 1048576 tokens. However, you requested 1048833 tokens (742842 in the messages, 305991 in the completion). Please reduce the length of the messages or completion.\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_request_error\"}}"
  let assert Refused(types.ContextTooLong, Some(400), _) =
    refusal.openai(400, deepseek)

  let llamacpp =
    "{\"error\":{\"message\":\"request (90000 tokens) exceeds the available context size (65536 tokens)\",\"type\":\"exceed_context_size_error\"}}"
  let assert Refused(types.ContextTooLong, Some(400), _) =
    refusal.openai(400, llamacpp)

  let overflow =
    "{\"error\":{\"message\":\"the prompt does not fit: it is 9100 tokens and the context is 8192, 908 tokens over.\",\"type\":\"invalid_request_error\",\"code\":null}}"
  let assert Refused(types.ContextTooLong, Some(400), _) =
    refusal.openai(400, overflow)
  let assert Refused(types.Rejected, Some(400), _) =
    refusal.openai(
      400,
      "{\"error\":{\"message\":\"the prompt does not fit the template\",\"type\":\"invalid_request_error\"}}",
    )

  // A 401 still blames the credential regardless of message text.
  let assert Refused(types.CredentialRejected, Some(401), _) =
    refusal.openai(401, deepseek)
  Nil
}
