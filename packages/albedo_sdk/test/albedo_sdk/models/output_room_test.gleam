import albedo_model as types
import albedo_model/size
import albedo_sdk/extension
import gleam/option.{None, Some}

fn dummy_upstream(output: extension.OutputCeiling) -> extension.Upstream {
  extension.Upstream(
    endpoint: "https://api.deepseek.com/v1",
    protocol: types.ChatCompletions,
    stream: fn(_, _) { Error(types.Cancelled) },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) { [] },
    images: types.any_images,
    output:,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: None,
    keeps_threads: False,
  )
}

pub fn binding_prepares_count_and_stream_but_only_caps_the_stream_test() -> Nil {
  let before = dummy_upstream(extension.NoCeiling)
  let expected = [types.User("prepared")]
  let route =
    extension.Upstream(
      ..before,
      stream: fn(request: types.Request, _) {
        assert request.input == expected
        assert request.max_output_tokens == Some(29)
        Error(types.Cancelled)
      },
      count: Some(fn(request: types.Request) {
        assert request.input == expected
        assert request.max_output_tokens == None
        Ok(2)
      }),
    )
  let bound =
    extension.bind_model(
      route,
      None,
      None,
      types.any_images,
      fn() { extension.ModelCeiling(29, None, "fixture") },
      fn(_) { expected },
    )
  let assert Some(count) = bound.count
  assert count(tiny_request()) == Ok(2)
  assert bound.stream(tiny_request(), fn(_) { types.Continue })
    == Error(types.Cancelled)
}

pub fn binding_does_not_override_a_provider_ceiling_test() -> Nil {
  let route = dummy_upstream(extension.ProviderCeiling)
  let bound =
    extension.bind_model(
      route,
      None,
      None,
      types.any_images,
      fn() { panic as "provider already sets the output limit" },
      fn(input) { input },
    )
  assert bound.output == extension.ProviderCeiling
  assert bound.count == None
}

fn tiny_request() -> types.Request {
  types.Request(
    model: "deepseek-flash",
    instructions: None,
    input: [types.User("hi")],
    tools: [],
    max_output_tokens: None,
    options: types.defaults,
  )
}

pub fn output_room_for_reserves_extra_margin_only_on_estimated_tokens_test() -> Nil {
  let window = Some(1_048_576)
  // Reported prefix (739,501) + small estimated delta (3,100): reserve is 1024 + 155 = 1179.
  let measured_prompt =
    size.total([
      size.Measured(739_501, size.ReportedUsage),
      size.Estimated(3100, size.Calibrated(1000)),
    ])
  assert extension.output_room_for(window, measured_prompt)
    == Some(1_048_576 - 742_601 - 1024 - 155)

  // Unmeasured estimate of the same size reserves 1024 + 5% (37,130).
  let estimated_prompt =
    size.total([size.Estimated(742_601, size.Calibrated(1000))])
  assert extension.output_room_for(window, estimated_prompt)
    == Some(1_048_576 - 742_601 - 1024 - 37_130)
}

pub fn as_sent_sized_uses_reported_total_and_locks_output_limit_test() -> Nil {
  let window = Some(1_048_576)
  let upstream =
    dummy_upstream(extension.ModelCeiling(393_216, window, "models.dev"))
  let prompt =
    size.total([
      size.Measured(739_501, size.ReportedUsage),
      size.Estimated(3100, size.Calibrated(1000)),
    ])
  let expected_room = 1_048_576 - 742_601 - 1024 - 155

  // Even though tiny_request() has only 2 bytes of text, as_sent_sized clamps
  // using the measured prompt total rather than re-estimating from bytes.
  let sent = extension.as_sent_sized(upstream, tiny_request(), prompt)
  assert sent.options.output_room == Some(expected_room)
  assert sent.max_output_tokens == Some(expected_room)

  // output_limit reads the resolved output_room instead of re-estimating.
  assert extension.output_limit(393_216, window, sent, upstream.endpoint)
    == extension.OutputLimit(expected_room, True)

  // Re-running as_sent on an already-resolved request leaves it unchanged.
  assert extension.as_sent(upstream, sent) == sent
}
