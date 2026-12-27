//// How hook verdicts combine. The arguments a call runs with must be the
//// ones the last hook was shown: a gating hook that approves what it saw
//// approves what runs.

import albedo_sdk/hook
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should

/// What one generated hook does.
type Action {
  Proceed
  Replace
  Block
  Halt
  Crash
}

fn call(arguments: String) -> hook.Event {
  hook.Calling(hook.Call("c1", "run", arguments, None))
}

/// A hook that notes the arguments it saw, then does `action`. A replacement
/// is named after its position, so each one differs.
fn hook_for(action: Action, position: Int) -> hook.Hook {
  let name = "h" <> int.to_string(position)
  #(name, fn(event) {
    let assert hook.Calling(hook.Call(arguments: seen, ..)) = event
    let verdict = hook.Verdict(..hook.proceed, notes: [name <> " saw " <> seen])
    case action {
      Proceed -> verdict
      Replace -> hook.Verdict(..verdict, arguments: Some(name))
      Block -> hook.Verdict(..verdict, block: Some(name))
      Halt -> hook.Verdict(..verdict, halt: Some(name))
      Crash -> panic as "boom"
    }
  })
}

/// The contract as a fold: each hook sees the previous replacement, the last
/// replacement runs, and the first block and the first halt win.
fn expected(
  actions: List(Action),
) -> #(Option(String), Option(String), Option(String), List(String)) {
  let #(_, replaced, block, halt, saw) =
    list.index_fold(
      actions,
      #("{}", None, None, None, []),
      fn(state, action, i) {
        let #(current, replaced, block, halt, saw) = state
        let name = "h" <> int.to_string(i)
        let saw = case action {
          Crash -> saw
          _ -> [name <> " saw " <> current, ..saw]
        }
        case action {
          Replace -> #(name, Some(name), block, halt, saw)
          Block -> #(current, replaced, option.or(block, Some(name)), halt, saw)
          Halt -> #(current, replaced, block, option.or(halt, Some(name)), saw)
          Proceed | Crash -> #(current, replaced, block, halt, saw)
        }
      },
    )
  #(replaced, block, halt, list.reverse(saw))
}

fn asked(
  actions: List(Action),
) -> #(Option(String), Option(String), Option(String), List(String)) {
  let verdict = hook.ask(list.index_map(actions, hook_for), call("{}")).verdict
  #(
    verdict.arguments,
    verdict.block,
    verdict.halt,
    list.filter(verdict.notes, fn(note) {
      !string.contains(note, " hook crashed: ")
    }),
  )
}

/// Every chain of exactly `length` actions.
fn chains(actions: List(Action), length: Int) -> List(List(Action)) {
  case length {
    0 -> [[]]
    _ ->
      list.flat_map(chains(actions, length - 1), fn(chain) {
        list.map(actions, fn(action) { [action, ..chain] })
      })
  }
}

pub fn the_arguments_that_run_are_the_ones_the_last_hook_saw_test() -> Nil {
  let rewriter = #("rewriter", fn(_) {
    hook.Verdict(..hook.proceed, arguments: Some("{\"safe\":true}"))
  })
  let gate = #("gate", fn(event) {
    let assert hook.Calling(hook.Call(arguments: seen, ..)) = event
    hook.Verdict(..hook.proceed, arguments: Some(seen <> " checked"))
  })
  let answer = hook.ask([rewriter, gate], call("{\"rm\":true}"))
  answer.verdict.arguments |> should.equal(Some("{\"safe\":true} checked"))
}

/// Every chain of up to four hooks, each of which proceeds, replaces,
/// blocks, halts, or crashes, against the fold model.
pub fn every_hook_chain_matches_the_fold_model_test() -> Nil {
  let actions = [Proceed, Replace, Block, Halt, Crash]
  let chains = list.flat_map([0, 1, 2, 3, 4], chains(actions, _))
  list.each(chains, fn(chain) {
    #(chain, asked(chain)) |> should.equal(#(chain, expected(chain)))
  })
}
