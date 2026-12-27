//// How the turn loop applies hook verdicts (robot-docs/hooks.md).
////
//// Defects: a blocked prompt still sent to the provider, a blocked call that
//// still runs, a hook's context or block reason missing from the next model
//// request, and a `Stopping` hook that keeps a turn going without bound or
//// stops short of its cap. The hooks extension only turns hooks.json into
//// these verdicts, so a fixture hook drives the real loop on the in-process
//// harness instead of a daemon.

import albedo/support/turn_harness as h
import albedo_file
import albedo_model as types
import albedo_property
import albedo_sdk/extension
import albedo_sdk/hook
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string

const max_held = 8

fn hooks(
  name: String,
  verdict: fn(hook.Event) -> hook.Verdict,
) -> extension.Extension {
  extension.Extension(
    name,
    "a fixture hook for the turn loop",
    [],
    [extension.hook_plugin(fn(_, event) { verdict(event) })],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn mentions(request: types.Request, text: String) -> Bool {
  string.contains(string.inspect(request), text)
}

/// A `Stopping` hook that blocks its first `holds` stops keeps the turn going
/// that many more steps, up to the cap, and is told how often it held. The
/// domain is small enough to check every count on both sides of the cap.
pub fn a_stop_hook_holds_the_turn_up_to_its_cap_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use holds <- list.each(upto(max_held + 3))
  let seen: Subject(Int) = process.new_subject()
  let replies =
    upto(max_held + 2) |> list.map(fn(n) { h.text(int.to_string(n)) })
  let harness =
    h.start(replies, [
      hooks("stopper", fn(event) {
        case event {
          hook.Stopping(held:, ..) -> {
            process.send(seen, held)
            case held < holds {
              True -> hook.Verdict(..hook.proceed, block: Some("KEEP_GOING"))
              False -> hook.proceed
            }
          }
          _ -> hook.proceed
        }
      }),
    ])
  let _ = h.say(harness, "go")
  h.idle(harness, 20_000)
  let requests = h.requests(harness)
  h.stop(harness)
  let steps = 1 + int.min(holds, max_held)
  assert list.length(requests) == steps
  // Every continuation carries the hook's reason to the model.
  assert list.drop(requests, 1) |> list.all(mentions(_, "KEEP_GOING"))
  // The hook is asked at each stop until it proceeds or the cap ends asking.
  let asked = int.min(holds + 1, max_held)
  assert drain(seen, []) == upto(asked)
}

pub fn a_blocked_prompt_never_reaches_the_provider_test() -> Nil {
  let harness =
    h.start([h.text("unused")], [
      hooks("gate", fn(event) {
        case event {
          hook.Prompted(..) -> hook.Verdict(..hook.proceed, block: Some("no"))
          _ -> hook.proceed
        }
      }),
    ])
  let _ = h.say(harness, "blocked prompt")
  h.idle(harness, 20_000)
  let requests = h.requests(harness)
  h.stop(harness)
  assert requests == []
}

/// A blocked call runs nothing and the model reads why; a finished call's
/// context reaches the next request.
pub fn a_blocked_call_has_no_effect_and_context_reaches_the_model_test() -> Nil {
  let harness =
    h.start([], [
      hooks("gate", fn(event) {
        case event {
          hook.Calling(hook.Call(id: "c1", ..)) ->
            hook.Verdict(..hook.proceed, block: Some("BLOCK_REASON"))
          hook.Called(hook.Call(id: "c2", ..), ..) ->
            hook.Verdict(..hook.proceed, context: ["POST_CONTEXT"])
          _ -> hook.proceed
        }
      }),
    ])
  let blocked = harness.workspace <> "/blocked"
  let allowed = harness.workspace <> "/allowed"
  h.push(harness, [
    h.python("c1", "open(" <> string.inspect(blocked) <> ", 'w').close()"),
    h.python("c2", "open(" <> string.inspect(allowed) <> ", 'w').close()"),
    h.text("done"),
  ])
  let _ = h.say(harness, "go")
  h.idle(harness, 60_000)
  let requests = h.requests(harness)
  let blocked_exists = albedo_file.is_file(blocked)
  let allowed_exists = albedo_file.is_file(allowed)
  h.stop(harness)
  assert list.length(requests) == 3
  assert !blocked_exists
  assert allowed_exists
  let assert [_, after_block, after_call] = requests
  assert mentions(after_block, "BLOCK_REASON")
  assert mentions(after_call, "POST_CONTEXT")
  assert !mentions(after_block, "POST_CONTEXT")
}

fn drain(subject: Subject(Int), seen: List(Int)) -> List(Int) {
  case process.receive(subject, 0) {
    Ok(held) -> drain(subject, [held, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// 0 up to, but not including, `n`.
fn upto(n: Int) -> List(Int) {
  int.range(0, n, [], list.prepend) |> list.reverse
}
