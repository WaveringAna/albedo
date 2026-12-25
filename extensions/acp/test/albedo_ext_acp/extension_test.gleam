//// What the acp extension tells core about a saved profile: how its agent
//// starts, which models it lists, and which efforts it takes. A wrong answer
//// here starts the wrong program or hides a model the agent offers.

import albedo_ext_acp
import albedo_ext_acp/extension as acp
import albedo_ext_acp/launch
import albedo_model as types
import albedo_sdk/extension.{AgentLaunch}
import albedo_sdk/profiles.{
  type Agent, Agent, Antigravity, FromEnvironment, GenericAgent, Literal,
}
import gleam/option.{None, Some}

fn agy() -> Agent {
  Agent(
    command: ["agy", "acp", "--verbose"],
    env: [#("KEY", FromEnvironment("AGY_KEY")), #("LEVEL", Literal("debug"))],
    mode: Some("plan"),
    flavor: Antigravity,
    models: ["gemini-4-neon", "claude-opus-5-5"],
    fallback: None,
  )
}

fn profile(
  name: String,
  extension: String,
  agent: option.Option(Agent),
) -> profiles.Provider {
  profiles.Provider(
    name,
    extension,
    "gemini-4-neon",
    types.Responses,
    None,
    None,
    None,
    None,
    None,
    agent,
    True,
  )
}

fn variable(name: String) -> option.Option(String) {
  case name {
    "AGY_KEY" -> Some("secret")
    _ -> None
  }
}

fn find(program: String) -> Result(String, Nil) {
  case program {
    "agy" -> Ok("/opt/bin/agy")
    _ -> Error(Nil)
  }
}

pub fn a_launch_finds_the_program_and_reads_references_test() -> Nil {
  assert launch.resolve(agy(), variable, find)
    == Ok(AgentLaunch(
      executable: "/opt/bin/agy",
      arguments: ["acp", "--verbose"],
      environment: [#("KEY", "secret"), #("LEVEL", "debug")],
      mode: Some("plan"),
      flavor: Antigravity,
    ))
}

pub fn a_launch_fails_without_its_program_or_a_variable_test() -> Nil {
  let assert Error(_) =
    launch.resolve(Agent(..agy(), command: ["other"]), variable, find)
  let assert Error(_) =
    launch.resolve(
      Agent(..agy(), env: [#("KEY", FromEnvironment("UNSET"))]),
      variable,
      find,
    )
  Nil
}

pub fn only_an_acp_profile_is_an_agents_test() -> Nil {
  let installed = [albedo_ext_acp.extension()]
  let generic = Agent(["sh"], [], None, GenericAgent, [], None)
  let assert Some(launch) = extension.agent_launch(installed, "acp")
  let assert Ok(AgentLaunch(arguments: [], flavor: GenericAgent, ..)) =
    launch(profile("mine", "acp", Some(generic)))
  let assert Error(_) = launch(profile("bare", "acp", None))
  assert option.is_none(extension.agent_launch(installed, "openai"))
}

// Clips reach a model only where that was seen to work: a Gemini model that
// Antigravity runs. Anywhere else a cell that shows one is told it cannot.
pub fn only_a_gemini_model_antigravity_runs_holds_clips_test() -> Nil {
  let mine = Some(profile("mine", "acp", Some(agy())))
  let seen = acp.limits(mine, "gemini-4-neon")
  assert seen.media == types.gemini_clips
  // Pictures a strategy renders for it are sized the way Gemini reads them.
  assert seen.vision == types.gemini_vision
  assert acp.limits(mine, "claude-opus-5-5") == types.any_images
  let generic = Agent(..agy(), flavor: GenericAgent)
  assert acp.limits(
      Some(profile("mine", "acp", Some(generic))),
      "gemini-4-neon",
    )
    == types.any_images
  assert acp.limits(None, "gemini-4-neon") == types.any_images
}

pub fn the_catalog_lists_what_agent_profiles_name_test() -> Nil {
  let other = Agent(..agy(), models: ["claude-opus-5-5", "local-model"])
  let bare =
    profiles.Provider(..profile("bare", "acp", None), model: "free-form")
  let saved = [
    profile("agy", "acp", Some(agy())),
    bare,
    profile("mine", "acp", Some(other)),
  ]
  assert acp.offered(saved)
    == ["gemini-4-neon", "claude-opus-5-5", "local-model"]
  assert acp.named(saved, "local-model")
  assert acp.named(saved, "free-form")
  assert !acp.named(saved, "gpt-unknown")
}

pub fn an_agent_profile_takes_the_thought_levels_test() -> Nil {
  let assert Some(rules) =
    extension.profile_model([albedo_ext_acp.extension()], "acp")
  assert rules.efforts(profile("agy", "acp", Some(agy())), "any-model")
    == Some([
      types.NoReasoning,
      types.Minimal,
      types.Low,
      types.Medium,
      types.High,
      types.XHigh,
      types.Max,
    ])
}
