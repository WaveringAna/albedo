//// Provider facts about output limits that the e2e fake cannot reach: it
//// serves loopback only, so neither an OpenRouter host nor a Bedrock ARN's
//// model can be put in front of it.

import albedo_ext_bedrock/profiles
import albedo_ext_openai/extension as openai
import albedo_sdk/extension
import gleam/option.{None, Some}

/// OpenRouter skips routes whose cap is below a request's limit, so it is
/// sent none it was not asked for; every other endpoint gets the ceiling.
pub fn only_openrouter_is_left_its_own_output_limit_test() -> Nil {
  assert openai.output_ceiling("https://openrouter.ai/api/v1")
    == extension.ProviderCeiling
  assert openai.output_ceiling("https://eu.OpenRouter.ai/api/v1")
    == extension.ProviderCeiling
  assert openai.output_ceiling("https://api.openai.com/v1")
    == extension.NoCeiling
  assert openai.output_ceiling("https://openrouter.ai.example/v1")
    == extension.NoCeiling
}

/// An inference profile ARN that names its model is looked up under that
/// model; an application profile no one resolved names nothing yet.
pub fn a_bedrock_arn_is_catalogued_under_the_model_it_names_test() -> Nil {
  let home = "/nonexistent"
  assert profiles.catalogued_id(home, "us.anthropic.claude-sonnet-5-5")
    == Some("us.anthropic.claude-sonnet-5-5")
  assert profiles.catalogued_id(
      home,
      "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-sonnet-5-5",
    )
    == Some("anthropic.claude-sonnet-5-5")
  assert profiles.catalogued_id(
      home,
      "arn:aws:bedrock:us-east-1:111122223333:inference-profile/us.anthropic.claude-sonnet-5-5",
    )
    == Some("us.anthropic.claude-sonnet-5-5")
  assert profiles.catalogued_id(
      home,
      "arn:aws:bedrock:us-east-1:111122223333:application-inference-profile/abc123",
    )
    == None
}
