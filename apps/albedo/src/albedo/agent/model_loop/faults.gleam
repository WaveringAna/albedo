//// What went wrong in a step's earlier attempts and is only forgiven so often.

import albedo/agent/model_loop/model_request
import albedo_model as types

pub type Faults {
  Faults(accepted_timeouts: Int, looped: Bool, nudged: Bool)
}

pub const none = Faults(0, False, False)

/// Retries for a call that timed out after the provider accepted it. The
/// provider was generating, and billing, the whole time, and the identical
/// request most likely thinks just as long again, so it gets one more go.
const accepted_timeout_retries = 1

/// The faults once an attempt failed with `error`.
pub fn add(faults: Faults, error: types.Error) -> Faults {
  case error, model_request.accepted_timeout(error) {
    types.Looped, _ -> Faults(..faults, looped: True)
    _, True -> Faults(..faults, accepted_timeouts: faults.accepted_timeouts + 1)
    _, False -> faults
  }
}

/// Whether the call may be tried again after these faults.
pub fn forgiven(faults: Faults) -> Bool {
  faults.accepted_timeouts <= accepted_timeout_retries
}

/// Whether `error` is the first time an answer looped.
pub fn first_loop(faults: Faults, error: types.Error) -> Bool {
  error == types.Looped && !faults.looped
}
