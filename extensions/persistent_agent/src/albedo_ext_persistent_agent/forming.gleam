//// What bounds an in-band memory: a turn's own request, sent again with a
//// note at its end that asks for a memory. The session's compaction policy
//// and the turn's output limit bound it as they bound a summary the fold
//// writes from rows.

import albedo_sdk/compaction
import albedo_sdk/compaction_prompt.{type Policy, Augment, Policy, ReplaceSystem}
import gleam/option.{type Option, None, Some}

/// What the note asks under the session's compaction `policy`, or `None`
/// when the policy replaces the system prompt: the turn's request carries
/// the session's own system prompt, so the memory waits for the fold, which
/// writes it from the rows under the policy's prompt.
pub fn instructions(text: String, policy: Option(Policy)) -> Option(String) {
  case policy {
    None -> Some(text)
    Some(Policy(Augment, custom)) -> Some(compaction.augmented(text, custom))
    Some(Policy(ReplaceSystem, _)) -> None
  }
}
