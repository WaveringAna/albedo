//// When a fold of a session's history that failed is worth trying again. A
//// strategy that refuses a fold spends the agent's summary prompts before
//// it does, and nothing differs at the next turn. So a failed fold waits
//// for the conversation to grow: by an eighth of what it held, and by twice
//// as much after each further failure, up to as much again as it held.

import gleam/int
import gleam/option.{type Option, None, Some}

/// The least growth a failed fold waits for, in tokens.
const least_tokens = 1024

/// A fold that failed: the tokens the conversation held then, and how many
/// folds have failed in a row.
pub type Failed {
  Failed(tokens: Int, times: Int)
}

/// A fold that failed with the conversation at `tokens`, after `earlier`.
pub fn failed(earlier: Option(Failed), tokens: Int) -> Failed {
  Failed(tokens, case earlier {
    Some(Failed(times:, ..)) -> times + 1
    None -> 1
  })
}

/// Whether a fold may be tried with the conversation at `tokens`.
pub fn due(failed: Option(Failed), tokens: Int) -> Bool {
  case failed {
    None -> True
    Some(Failed(held, times)) -> tokens >= held + wait(held, times)
  }
}

fn wait(held: Int, times: Int) -> Int {
  let step = int.max(held / 8, least_tokens)
  case times {
    1 -> step
    2 -> step * 2
    3 -> step * 4
    _ -> step * 8
  }
}
