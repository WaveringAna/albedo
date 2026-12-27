//// A model that calls a kernel binding by name, as if it were a tool, runs
//// that binding in the kernel: the binding is not offered as a tool, but a
//// call naming it is not refused as unknown either.
////
//// Defect: such a call answered with "unknown tool" (or run outside the
//// kernel), so the model never sees the binding's own answer. The turn runs
//// on the in-process harness with a real kernel.

import albedo/support/turn_harness as h
import albedo_model as types
import gleam/list
import gleam/string

pub fn a_call_naming_a_binding_runs_it_in_the_kernel_test() -> Nil {
  // The call passes {"code": ...}, which display itself rejects: the error
  // can only come from the binding.
  let harness =
    h.start([h.call("c1", "display", "display()"), h.text("done")], [])
  let _ = h.say(harness, "call display as a tool")
  h.idle(harness, 60_000)
  let assert [first, second] =
    h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
  assert !list.any(first.tools, fn(tool: types.Tool) { tool.name == "display" })
  assert string.contains(
    string.inspect(second.input),
    "display() got an unexpected keyword argument",
  )
  h.stop(harness)
}
