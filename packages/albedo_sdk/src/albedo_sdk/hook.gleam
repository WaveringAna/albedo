//// Hooks: what a turn asks its extensions as it goes, and how their answers
//// combine. An extension contributes one with `HookPlugin`, or from a
//// managed contribution; see robot-docs/hooks.md.

import albedo_protect
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/storage
import albedo_wire
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What a hook is asked with: the session whose turn it is, the workspace
/// the session loaded, and the hook's own extension's storage handle bound
/// to that session. The host builds it when it asks (`composition.hooks`),
/// so read the handle here instead of capturing one when the hook is
/// prepared: a captured handle is copied with every copy of the
/// composition.
pub type Context {
  Context(session: String, workspace: String, storage: storage.Storage)
}

pub type Event {
  /// A user message is about to start a turn.
  Prompted(text: String, human: Option(String))
  /// A tool call is about to run.
  Calling(call: Call)
  /// It finished; a refused call's `output` is its refusal.
  Called(call: Call, output: String, started_ms: Int, finished_ms: Int)
  /// The model ended its turn without calling a tool, or ended the step
  /// quietly (`end_turn()`); hooks already kept this turn going `held`
  /// times. `quieted` is true when `end_turn()` ended the step, and
  /// `awaiting` is true when a live non-service background job or
  /// backgrounded cell has a completion wake pending.
  Stopping(reply: String, held: Int, quieted: Bool, awaiting: Bool)
  /// A strategy is about to fold history. Context a hook gives reaches the
  /// summaries, merges and notes rewrites of this fold, never the
  /// transcript; a block or halt cannot stop it. A hook reports its own
  /// work through `running` so clients show it. `ask` puts a question to
  /// the session's model at the end of the request as it stands, under its
  /// own prompt and tools, so a warm cache serves that prefix, and answers
  /// the reply, or why it cannot. Its call runs no hooks and changes no
  /// transcript.
  PreCompact(
    strategy: String,
    trigger: CompactionTrigger,
    history_items: Int,
    before_tokens: Option(Int),
    running: fn(Running) -> Nil,
    ask: fn(String) -> Result(String, String),
  )
  /// A fold changed the saved state; the counts are None when the request
  /// after it could not be projected.
  PostCompact(
    strategy: String,
    trigger: CompactionTrigger,
    before_tokens: Option(Int),
    after_tokens: Option(Int),
    folds: Option(Int),
    remaining_items: Option(Int),
    running: fn(Running) -> Nil,
  )
}

/// What the hooks around a fold are doing: the hook `name` started
/// (hooks.json's commands run as one, "hooks.json"), is waiting on the
/// model's reply to its `ask`, or all of them finished.
pub type Running {
  Started(name: String)
  Asking(name: String)
  Finished
}

/// What started a fold: the user's /compact, the request reaching its
/// strategy's trigger, or the provider refusing it as too long.
pub type CompactionTrigger {
  Manual
  Automatic
  Overflow
}

/// The trigger as Claude Code's hooks name it, which their matchers match.
pub fn compaction_trigger(trigger: CompactionTrigger) -> String {
  case trigger {
    Manual -> "manual"
    Automatic -> "auto"
    Overflow -> "overflow"
  }
}

/// A model tool call, or `run`, `files.edit` or `files.write` inside a cell,
/// whose `within` is the model call that ran the cell. A model tool call has
/// None, and a call the kernel makes outside a cell has an empty one.
pub type Call {
  Call(id: String, name: String, arguments: String, within: Option(String))
}

pub type Verdict {
  Verdict(
    /// Refuse the call or prompt, or (`Stopping`) keep the turn going; the
    /// model reads the reason.
    block: Option(String),
    /// `Calling`: the JSON arguments to run the call with instead.
    arguments: Option(String),
    /// Model-visible text, committed as user input.
    context: List(String),
    /// Shown to the user, never to the model.
    notes: List(String),
    /// End the turn.
    halt: Option(String),
  )
}

pub const proceed = Verdict(None, None, [], [], None)

/// A contributed hook, already given its `Context`, and the extension it
/// belongs to.
pub type Hook =
  #(String, fn(Event) -> Verdict)

/// What every hook said, merged, which extension the block or halt that won
/// came from, and the context each hook gave, still under its author.
pub type Answer {
  Answer(verdict: Verdict, by: String, context: List(Given))
}

/// Context `by` gave the model.
pub type Given {
  Given(by: String, text: String)
}

/// Asks every hook in order. Rewrites chain: each hook sees the arguments
/// the previous rewrite left, and the last rewrite is what runs, so a later
/// hook that approves a call approves what executes. The first block and the
/// first halt win over any rewrite, and a crashed hook is a note. Context comes back under the extension that wrote it
/// (`Answer.context`), so the transcript never shows it as the user's.
pub fn ask(hooks: List(Hook), event: Event) -> Answer {
  let #(_, answer) =
    list.fold(hooks, #(event, Answer(proceed, "", [])), fn(state, hook) {
      let #(event, Answer(verdict, by, context)) = state
      let #(name, ask) = hook
      let next = case albedo_protect.attempt(fn() { ask(event) }) {
        Ok(next) -> next
        Error(crash) ->
          Verdict(..proceed, notes: [name <> " hook crashed: " <> crash])
      }
      let event = case event, next.arguments {
        Calling(call), Some(arguments) -> Calling(Call(..call, arguments:))
        _, _ -> event
      }
      let by = case verdict.block, verdict.halt, next.block, next.halt {
        None, None, Some(_), _ | None, None, _, Some(_) -> name
        _, _, _, _ -> by
      }
      let given = list.map(next.context, Given(name, _))
      #(event, Answer(merge(verdict, next), by, list.append(context, given)))
    })
  answer
}

fn merge(first: Verdict, next: Verdict) -> Verdict {
  Verdict(
    block: option.or(first.block, next.block),
    arguments: option.or(next.arguments, first.arguments),
    context: list.append(first.context, next.context),
    notes: list.append(first.notes, next.notes),
    halt: option.or(first.halt, next.halt),
  )
}

/// The `hook.call` and `hook.called` host route a kernel reports its inner
/// calls through; a halt inside a cell refuses the call.
pub fn route(hooks: List(Hook)) -> host.Route {
  #("hook", fn(_context, method, args) {
    let call_keys = ["id", "name", "arguments", "within"]
    let invalid = #("invalid", "invalid hook event")
    let call = {
      use id <- decode.field("id", decode.string)
      use name <- decode.field("name", decode.string)
      use arguments <- decode.field("arguments", decode.string)
      use within <- decode.field("within", decode.optional(decode.string))
      decode.success(Call(id, name, arguments, within))
    }
    let event = case method {
      "hook.call" ->
        rpc.args(args, call_keys, decode.map(call, Calling), invalid)
      "hook.called" ->
        rpc.args(
          args,
          ["call", "output", "started_ms", "finished_ms"],
          {
            use call <- decode.field(
              "call",
              albedo_wire.closed(call_keys, call),
            )
            use output <- decode.field("output", decode.string)
            use started <- decode.field("started_ms", decode.int)
            use finished <- decode.field("finished_ms", decode.int)
            decode.success(Called(call, output, started, finished))
          },
          invalid,
        )
      _ -> Error(#("unknown_method", "Unknown hook method: " <> method))
    }
    use event <- result.try(event)
    {
      let verdict = ask(hooks, event).verdict
      Ok(
        json.object([
          #(
            "block",
            json.nullable(option.or(verdict.block, verdict.halt), json.string),
          ),
          #("arguments", json.nullable(verdict.arguments, json.string)),
          #("context", json.array(verdict.context, json.string)),
          #("notes", json.array(verdict.notes, json.string)),
        ]),
      )
    }
  })
}
