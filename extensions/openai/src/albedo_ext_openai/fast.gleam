//// OpenAI Fast API eligibility based on documented endpoint and exact model IDs.
//// This reports documented request compatibility, not account entitlement or live serving.

import albedo_model as types
import gleam/list

pub const source =
  "OpenAI Fast mode docs (https://developers.openai.com/api/docs/guides/fast-mode; https://developers.openai.com/api/docs/pricing?latest-pricing=fast); documented model/endpoint compatibility only, account entitlement and actual serving remain upstream-controlled"

pub const mode = "fast"

const models = [
  "gpt-6-astra", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-sol", "gpt-6-luna",
  "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5", "gpt-5.4",
  "gpt-5.4-mini", "gpt-5.2", "gpt-5.1", "gpt-5", "gpt-5-mini", "gpt-4.1",
  "gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o", "gpt-4o-2024-05-13", "gpt-4o-mini",
  "o3", "o4-mini",
]

pub fn supports(model: String, endpoint: String) -> Bool {
  canonical(endpoint) && list.contains(models, model)
}

/// Recheck the actual account endpoint and request model on every attempt.
pub fn request_for_mode(
  endpoint: String,
  request: types.Request,
  enabled: Bool,
) -> Result(types.Request, types.Error) {
  use model <- types.for_fast_mode(request, enabled)
  case supports(model, endpoint) {
    True -> Ok(mode)
    False ->
      Error(types.InvalidRequest(
        "OpenAI Fast mode is not documented for this endpoint and model",
      ))
  }
}

/// Whether `endpoint` is OpenAI's own API root.
pub fn canonical(endpoint: String) -> Bool {
  endpoint == "https://api.openai.com/v1"
  || endpoint == "https://api.openai.com/v1/"
}
