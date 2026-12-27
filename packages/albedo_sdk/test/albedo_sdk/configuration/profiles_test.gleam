//// A saved profile's `agent` object: what is kept, what is refused, and that
//// normalizing loses none of it. A launch built from a field this module
//// dropped or misread would start the wrong program.

import albedo_sdk/profiles.{
  Agent, Antigravity, FromEnvironment, GenericAgent, Literal,
}
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}

fn profile(agent: String) -> Dynamic {
  let assert Ok(saved) =
    json.parse(
      "{\"extension\":\"acp\",\"model\":\"gemini-4-neon\",\"protocol\":\"responses\",\"agent\":"
        <> agent
        <> "}",
      decode.dynamic,
    )
  saved
}

const whole =
  "{\"command\":[\"agy\",\"acp\"],\"env\":{\"B\":{\"env\":\"HOME\"},\"A\":\"1\"},\"mode\":\"plan\",\"flavor\":\"antigravity\",\"models\":[\"gemini-4-neon\",\"claude-opus-5-5\",\"gemini-4-neon\"],\"fallback\":\"claude\"}"

pub fn a_saved_agent_is_read_whole_test() -> Nil {
  let assert Ok(saved) = profiles.decode_saved("agy", profile(whole))
  assert saved.agent
    == Some(Agent(
      command: ["agy", "acp"],
      env: [#("A", Literal("1")), #("B", FromEnvironment("HOME"))],
      mode: Some("plan"),
      flavor: Antigravity,
      models: ["gemini-4-neon", "claude-opus-5-5"],
      fallback: Some("claude"),
    ))
}

pub fn an_agent_needs_only_its_command_test() -> Nil {
  let assert Ok(saved) =
    profiles.decode_saved("mine", profile("{\"command\":[\"/opt/agent\"]}"))
  assert saved.agent
    == Some(Agent(["/opt/agent"], [], None, GenericAgent, [], None))
  let assert Ok(plain) = profiles.decode_saved("plain", profile("null"))
  assert plain.agent == None
}

pub fn normalizing_keeps_the_agent_test() -> Nil {
  list.each([whole, "{\"command\":[\"/opt/agent\",\"--flag\"]}"], fn(agent) {
    let assert Ok(before) = profiles.validate_profile("agy", profile(agent))
    let assert Ok(fields) = profiles.normalize_profile("agy", profile(agent))
    let normalized =
      dynamic.properties(
        dict.to_list(fields)
        |> list.map(fn(field) { #(dynamic.string(field.0), field.1) }),
      )
    let assert Ok(after) = profiles.validate_profile("agy", normalized)
    assert option.is_some(before.agent)
    assert after.agent == before.agent
  })
}

pub fn an_unusable_agent_is_refused_test() -> Nil {
  [
    "{}",
    "{\"command\":[]}",
    "{\"command\":[\" \"]}",
    "{\"command\":\"agy acp\"}",
    "{\"command\":[\"agy\",\"a\\u0000b\"]}",
    "{\"command\":[\"agy\"],\"args\":[\"acp\"]}",
    "{\"command\":[\"agy\"],\"flavor\":\"claude\"}",
    "{\"command\":[\"agy\"],\"env\":{\"1X\":\"v\"}}",
    "{\"command\":[\"agy\"],\"env\":{\"A=B\":\"v\"}}",
    "{\"command\":[\"agy\"],\"env\":{\"A\":{\"file\":\"x\"}}}",
    "{\"command\":[\"agy\"],\"env\":{\"A\":{\"env\":\"\"}}}",
    "{\"command\":[\"agy\"],\"env\":{\"A\":{\"env\":\"B\",\"more\":\"c\"}}}",
    "{\"command\":[\"agy\"],\"mode\":\"\"}",
    "{\"command\":[\"agy\"],\"models\":[\"\"]}",
    "{\"command\":[\"agy\"],\"models\":[\" padded\"]}",
    "{\"command\":[\"agy\"],\"fallback\":\"\"}",
    "{\"command\":[\"agy\"],\"fallback\":\"agy\"}",
  ]
  |> list.each(fn(agent) {
    assert #(
        agent,
        option.from_result(profiles.validate_profile("agy", profile(agent))),
      )
      == #(agent, None)
    assert #(
        agent,
        option.from_result(profiles.decode_saved("agy", profile(agent))),
      )
      == #(agent, None)
  })
}

pub fn a_fallback_may_name_another_profile_test() -> Nil {
  let agent = "{\"command\":[\"agy\"],\"fallback\":\"agy\"}"
  let assert Ok(_) = profiles.validate_profile("other", profile(agent))
  let assert Ok(_) = profiles.decode_saved("other", profile(agent))
  Nil
}
