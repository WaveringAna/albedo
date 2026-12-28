//// Compaction instruction policies shared across prompt-value boundaries.

import albedo_wire/common
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/string

pub type Mode {
  Augment
  ReplaceSystem
}

pub type Policy {
  Policy(mode: Mode, instructions: String)
}

pub fn validate(policy: Policy) -> Result(Nil, String) {
  use <- bool.guard(
    when: string.code_unit_size(policy.instructions) > 32_768,
    return: Error("compaction instructions exceed 32768 UTF-8 bytes"),
  )
  use <- bool.guard(
    when: string.trim(policy.instructions) == "",
    return: Error("compaction instructions must not be whitespace-only"),
  )
  Ok(Nil)
}

pub fn to_wire(policy: Policy) -> common.PersonaCompactionPolicy {
  common.PersonaCompactionPolicy(
    mode: case policy.mode {
      Augment -> common.PersonaCompactionPolicyModeAugment
      ReplaceSystem -> common.PersonaCompactionPolicyModeReplaceSystem
    },
    instructions: policy.instructions,
  )
}

pub fn from_wire(policy: common.PersonaCompactionPolicy) -> Policy {
  Policy(
    mode: case policy.mode {
      common.PersonaCompactionPolicyModeAugment -> Augment
      common.PersonaCompactionPolicyModeReplaceSystem -> ReplaceSystem
    },
    instructions: policy.instructions,
  )
}

pub fn encode(policy: Policy) -> json.Json {
  common.encode_persona_compaction_policy(to_wire(policy))
}

pub fn decoder() -> decode.Decoder(Policy) {
  use value <- decode.then(common.persona_compaction_policy_decoder())
  let policy = from_wire(value)
  case validate(policy) {
    Ok(Nil) -> decode.success(policy)
    Error(message) -> decode.failure(policy, message)
  }
}
