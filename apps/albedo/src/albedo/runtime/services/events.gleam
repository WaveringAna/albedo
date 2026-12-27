//// The `kernel_events` capability: post an unsolicited event frame to a
//// session's kernel. The kernel handle comes from the session actor's
//// `KernelEnsure` operation, which boots one when the session keeps none and
//// answers an error when it is ending; the post itself then runs outside the
//// actor, because a frame write that waits on the kernel must not hold the
//// session up. The caller decides what a failed post means for its feature.

import albedo/kernel as kernel_runtime
import albedo/runtime/services/command_state
import albedo_sdk/command
import albedo_sdk/kernel as sdk_kernel
import gleam/json
import gleam/option.{None, Some}

/// The capability over every session's kernel.
pub fn capability() -> sdk_kernel.Events {
  sdk_kernel.Events(post: post)
}

fn post(
  session: String,
  name: String,
  payload: json.Json,
) -> Result(Nil, String) {
  case command_state.context(session).state(command.KernelEnsure) {
    Ok(command.AttachedKernel(Some(kernel))) ->
      kernel_runtime.post_event(kernel, name, payload)
    Ok(command.AttachedKernel(None)) ->
      Error("session " <> session <> " has no attached kernel")
    Ok(_) -> Error("the kernel read answered another result")
    Error(error) -> Error(command.state_error_text(error))
  }
}
