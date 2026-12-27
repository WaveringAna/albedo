//// Claude Code compatible command hooks from `$ALBEDO_HOME/hooks.json`,
//// built on the hook seam: each step of a turn runs the commands configured
//// for its Claude Code event (priv/python/runtime/process/albedo_hook_command.py), then the
//// Python hooks the session set for itself (`session`, `running`), and
//// answers their merged verdict. See robot-docs/hooks.md.

import albedo_ext_hooks/generated/sql/session_sql
import albedo_ext_hooks/running
import albedo_ext_hooks/session
import albedo_ext_hooks/transfer
import albedo_file
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/helper
import albedo_sdk/hook
import albedo_sdk/http_api
import albedo_sdk/kernel
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/regexp
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "hooks",
    "Claude Code compatible command hooks from $ALBEDO_HOME/hooks.json, and a session's own Python hooks",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: instructions,
          python_modules: ["hooks"],
        ),
      ),
      // The session's own hooks run in its kernel, which only startup's
      // capability reaches, and wait on the daemon's `Waits`, which the
      // routes answer.
      extension.StartupPlugin(fn(host) {
        use waits <- result.try(
          running.start()
          |> result.replace_error("could not start the session hook waits"),
        )
        Ok([
          extension.StartedTool(
            extension.ToolContribution(
              ..extension.empty_tool_contribution,
              routes: [session.route(waits)],
            ),
          ),
          extension.StartedHook(
            fn(context, event) {
              fire(
                waits,
                host.kernel_events,
                settings.home() <> "/hooks.json",
                context,
                event,
              )
            },
            fn() {
              let config = settings.home() <> "/hooks.json"
              case
                configured(config, "PreToolUse")
                || configured(config, "PostToolUse")
              {
                True -> None
                False -> Some([])
              }
            },
          ),
        ])
      }),
    ],
    extension.schema_initialise(session_sql.initialise_schema),
    tables: session.tables,
    uses: uses,
  )
}

/// Posts frames that run the session's own hooks to its kernel
/// (`KernelEvents`, which needs `Sessions` beside it).
const uses = [capability.KernelEvents, capability.Sessions]

/// The commands hooks.json sets for `event`, then the session's own hooks,
/// each seeing the arguments the one before it rewrote. A compaction phase
/// is shown running while either works.
fn fire(
  waits: running.Waits,
  events: kernel.Events,
  config: String,
  context: hook.Context,
  event: hook.Event,
) -> hook.Verdict {
  let #(name, subject, _) = described(context, event)
  let #(own, unread) = own_hooks(context, event, name)
  let hooks =
    list.flatten([
      case config_state(config, name, unmatched(_, subject)) {
        Absent | Unconfigured -> []
        Configured | Oversized -> [
          #("hooks.json", commands(config, context, _)),
        ]
      },
      case own {
        [] -> []
        _ -> [#("session hooks", owned(waits, events, context, own, _))]
      },
    ])
  use <- bool.guard(
    list.is_empty(hooks),
    hook.Verdict(..hook.proceed, notes: unread),
  )
  let verdict = hook.ask(hooks, event).verdict
  case event {
    hook.PreCompact(running:, ..) | hook.PostCompact(running:, ..) ->
      running(hook.Finished)
    _ -> Nil
  }
  hook.Verdict(..verdict, notes: list.append(unread, verdict.notes))
}

/// The session's hooks for `name`. A call a cell makes holds the kernel's
/// loop until it returns, so the kernel runs the session's hooks on those
/// itself and none are read here.
fn own_hooks(
  context: hook.Context,
  event: hook.Event,
  name: String,
) -> #(List(session.Hook), List(String)) {
  case event {
    hook.Calling(hook.Call(within: Some(_), ..))
    | hook.Called(hook.Call(within: Some(_), ..), ..) -> #([], [])
    _ ->
      case session.for_event(context.storage, context.session, name) {
        Ok(hooks) -> #(hooks, [])
        Error(why) -> #([], ["session hooks failed open: " <> why])
      }
  }
}

fn commands(
  config: String,
  context: hook.Context,
  event: hook.Event,
) -> hook.Verdict {
  let #(name, subject, input) = described(context, event)
  let request =
    object([
      #("config", quote(config)),
      #("event", quote(name)),
      #("subject", quote(subject)),
      #("input", input),
    ])
  case event {
    hook.PreCompact(running:, ..) | hook.PostCompact(running:, ..) -> {
      running(hook.Started("hooks.json"))
      evaluate_with(config, name, subject, request, True)
    }
    _ -> evaluate(config, name, subject, request)
  }
}

/// A PreCompact hook may ask the model, and gets the longer wait for it.
fn owned(
  waits: running.Waits,
  events: kernel.Events,
  context: hook.Context,
  own: List(session.Hook),
  event: hook.Event,
) -> hook.Verdict {
  let #(name, subject, input) = described(context, event)
  let #(wait_ms, ask, report) = case event {
    hook.PreCompact(ask:, running:, ..) -> #(30_000, Some(ask), running)
    hook.PostCompact(running:, ..) -> #(12_000, None, running)
    _ -> #(30_000, None, fn(_) { Nil })
  }
  // The kernel names each hook as it starts; the first is shown until then.
  case own {
    [first, ..] -> report(hook.Started(first.name))
    [] -> Nil
  }
  running.run(
    waits,
    events,
    context.session,
    running.Run(
      name,
      subject,
      input,
      list.map(own, session.to_json),
      wait_ms,
      ask,
      report,
    ),
  )
}

/// The Claude Code event `event` is, what its matchers test, and its input
/// as a hooks.json command reads it, as JSON text.
fn described(
  context: hook.Context,
  event: hook.Event,
) -> #(String, String, String) {
  let #(name, subject, fields) = case event {
    hook.Prompted(text, _) -> #("UserPromptSubmit", "", [
      #("prompt", quote(text)),
    ])
    hook.Calling(call) -> #("PreToolUse", tool(call.name), tool_fields(call))
    hook.Called(call, output, ..) -> #("PostToolUse", tool(call.name), [
      #("tool_response", raw(output)),
      ..tool_fields(call)
    ])
    hook.Stopping(reply, held, ..) -> #("Stop", "", [
      #("stop_hook_active", json.to_string(json.bool(held > 0))),
      #("last_assistant_message", quote(reply)),
    ])
    hook.PreCompact(strategy, trigger, history_items, before_tokens, ..) -> #(
      "PreCompact",
      hook.compaction_trigger(trigger),
      [
        #("history_items", int.to_string(history_items)),
        ..compaction_fields(strategy, trigger, before_tokens)
      ],
    )
    hook.PostCompact(
      strategy,
      trigger,
      before_tokens,
      after_tokens,
      folds,
      remaining_items,
      _,
    ) -> #("PostCompact", hook.compaction_trigger(trigger), [
      #("after_tokens", nullable_int(after_tokens)),
      #("folds", nullable_int(folds)),
      #("remaining_items", nullable_int(remaining_items)),
      ..compaction_fields(strategy, trigger, before_tokens)
    ])
  }
  #(
    name,
    subject,
    object([
      #("session_id", quote(context.session)),
      #("cwd", quote(context.workspace)),
      #("hook_event_name", quote(name)),
      #("transcript_path", quote("")),
      #("permission_mode", quote("default")),
      ..fields
    ]),
  )
}

fn compaction_fields(
  strategy: String,
  trigger: hook.CompactionTrigger,
  before_tokens: option.Option(Int),
) -> List(#(String, String)) {
  [
    #("strategy", quote(strategy)),
    #("trigger", quote(hook.compaction_trigger(trigger))),
    #("before_tokens", nullable_int(before_tokens)),
  ]
}

fn nullable_int(value: option.Option(Int)) -> String {
  json.to_string(json.nullable(value, json.int))
}

/// Runs the commands `config` sets for `event`, answering the helper's
/// verdict, or proceeding without starting it when none can match. An
/// oversized file fails open in Gleam without spawning the helper.
@internal
pub fn evaluate(
  config: String,
  event: String,
  subject: String,
  request: String,
) -> hook.Verdict {
  evaluate_with(config, event, subject, request, False)
}

/// A compaction phase waits at most 12 s on its helper and fails open even
/// on a verdict too large to read, since nothing in it could stop the fold.
fn evaluate_with(
  config: String,
  event: String,
  subject: String,
  request: String,
  compacting: Bool,
) -> hook.Verdict {
  case config_state(config, event, unmatched(_, subject)) {
    Absent | Unconfigured -> hook.proceed
    Oversized ->
      failed(
        config <> " exceeds " <> int.to_string(max_config_bytes) <> " bytes",
      )
    // The helper enforces each command's own timeout; this only stops
    // waiting on a helper that outlives every one of them.
    Configured -> {
      let run = helper.run(
        "runtime/process/albedo_hook_command.py",
        "hook",
        request,
        _,
      )
      case compacting {
        False -> answer(run(660_000))
        True ->
          case run(12_000) {
            helper.Overflowed(_) ->
              failed("its helper's verdict was too large to read")
            outcome -> answer(outcome)
          }
      }
    }
  }
}

/// The verdict a helper run gives. Hooks fail open when they cannot be asked,
/// but a helper that overflowed its output may have been answering with a
/// block among it, so that ends the turn instead: acting on part of an
/// answer could drop a denial.
@internal
pub fn answer(outcome: helper.Outcome) -> hook.Verdict {
  case outcome {
    helper.Exited(0, output) -> {
      let answer = string.trim(output)
      json.parse(answer, running.verdict())
      |> result.lazy_unwrap(fn() { failed("its helper answered " <> answer) })
    }
    helper.Exited(status, output) ->
      failed("its helper exited " <> int.to_string(status) <> ": " <> output)
    helper.Overflowed(_) -> closed("its helper's verdict was too large to read")
    helper.StartFailed(reason) -> failed(reason)
    helper.TimedOut -> failed("its helper did not answer")
  }
}

/// The names Claude Code's matchers use for albedo's tools inside a cell.
fn tool(name: String) -> String {
  case name {
    "run" -> "Bash"
    "files.edit" -> "Edit"
    "files.write" -> "Write"
    _ -> name
  }
}

fn tool_fields(call: hook.Call) -> List(#(String, String)) {
  [
    #("tool_name", quote(tool(call.name))),
    #("tool_input", raw(call.arguments)),
    #("tool_use_id", quote(call.id)),
  ]
}

fn failed(reason: String) -> hook.Verdict {
  hook.Verdict(..hook.proceed, notes: ["hooks failed open: " <> reason])
}

fn closed(reason: String) -> hook.Verdict {
  let reason = "hooks failed closed: " <> reason
  hook.Verdict(..hook.proceed, halt: Some(reason), notes: [reason])
}

/// A JSON object from members that are already JSON text, so a tool call's
/// arguments ride along unparsed.
fn object(members: List(#(String, String))) -> String {
  "{"
  <> string.join(
    list.map(members, fn(member) { quote(member.0) <> ":" <> member.1 }),
    ",",
  )
  <> "}"
}

fn quote(text: String) -> String {
  json.to_string(json.string(text))
}

/// `text` itself if it is JSON, else a JSON string of it.
fn raw(text: String) -> String {
  case json.parse(text, decode.dynamic) {
    Ok(_) -> text
    Error(_) -> quote(text)
  }
}

const max_config_bytes = 1_048_576

type ConfigState {
  Absent
  Unconfigured
  Configured
  Oversized
}

/// Whether `config` may set a command for `event`. A missing or unreadable
/// file sets none, and neither does a `hooks` object without a non-empty list
/// for the event. Anything else, including a file that does not parse or
/// exceeds `max_config_bytes`, counts as configured so evaluation reports it.
pub fn configured(config: String, event: String) -> Bool {
  case config_state(config, event, fn(_) { False }) {
    Configured | Oversized -> True
    Absent | Unconfigured -> False
  }
}

fn config_state(
  config: String,
  event: String,
  skips: fn(decode.Dynamic) -> Bool,
) -> ConfigState {
  case albedo_file.read_prefix(config, max_config_bytes + 1) {
    Error(_) -> Absent
    Ok(bytes) -> parse_config_state(bytes, event, skips)
  }
}

fn parse_config_state(
  bytes: BitArray,
  event: String,
  skips: fn(decode.Dynamic) -> Bool,
) -> ConfigState {
  use <- bool.guard(
    when: bit_array.byte_size(bytes) > max_config_bytes,
    return: Oversized,
  )
  let hooks = decode.at(["hooks"], decode.dict(decode.string, decode.dynamic))
  // strict, because python uses the last of two same keys and gleam the first
  case http_api.strict_json_bytes(bytes) |> result.map(decode.run(_, hooks)) {
    Ok(Ok(hooks)) -> {
      let groups =
        dict.get(hooks, event)
        |> result.try(fn(groups) {
          decode.run(groups, decode.list(decode.dynamic))
          |> result.replace_error(Nil)
        })
        |> result.unwrap([])
      case list.all(groups, skips) {
        True -> Unconfigured
        False -> Configured
      }
    }
    _ -> Configured
  }
}

/// Only decides for characters that erlang's `re` and python read the same way.
@internal
pub fn unmatched(group: decode.Dynamic, subject: String) -> Bool {
  case decode.run(group, decode.at(["matcher"], decode.string)) {
    Ok(matcher) ->
      found("\\A[A-Za-z0-9_ |^$-]+\\z", matcher) == Ok(True)
      && found("\\A[ -~]*\\z", subject) == Ok(True)
      && found(matcher, subject) == Ok(False)
    Error(_) -> False
  }
}

fn found(pattern: String, text: String) -> Result(Bool, regexp.CompileError) {
  regexp.from_string(pattern) |> result.map(regexp.check(_, text))
}

const instructions =
  "Your session can set its own Python hooks, which run in this kernel around your turns and folds. Write a plain module-level def or async def without closures, fn(event), and await hooks.set(name, event, fn, matcher=\"\") to add or replace it; the daemon saves its source and the kernel rebuilds it after a restart. event is one of PreCompact, PostCompact, UserPromptSubmit, PreToolUse, PostToolUse or Stop, and matcher is a regex over the trigger (manual, auto or overflow) on the compaction events and the tool name (Bash, Edit and Write for run, files.edit and files.write in a cell) on the tool events; empty matches all. The event record carries what a Claude Code command hook reads (event.event, event.cwd, event.strategy, event.trigger, event.tool_name, event.tool_input, ...). Return None to proceed, a str to add it as context (on PreCompact it steers that fold's summaries and notes, never the transcript), or a dict with block, halt, arguments, context or notes. On PreCompact, await event.ask(question) puts a question to you at the end of the conversation as it stands and returns your plain-text reply. A hook that raises or runs past its time fails open; on a call a cell makes, it runs while the cell waits, so it cannot await kernel tools there. await hooks.list() returns them as Hook records, await hooks.remove(name) and await hooks.clear() drop them; they last until the session is deleted. Use one for something you know matters, such as an open task or exact identifiers a fold must keep, or a check before a write."
