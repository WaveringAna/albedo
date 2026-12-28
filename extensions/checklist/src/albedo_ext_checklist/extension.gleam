//// A per-session checklist the model keeps while it works. The model adds
//// and checks off items from Python (`checklist.add`), the person adds one
//// with `/checklist`, and when the model finishes what the person asked with
//// items still open it is reminded of them once. The items move with their
//// session to another daemon and are deleted with it.
////
//// This extension is the worked example in docs/extensions.md.

import albedo_ext_checklist/generated/sql/ledger_sql
import albedo_ext_checklist/ledger
import albedo_ext_checklist/stats
import albedo_ext_checklist/transfer
import albedo_sdk/capability
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/host
import albedo_sdk/migration
import albedo_sdk/rpc
import albedo_sdk/storage
import albedo_wire_router as router
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    name: "checklist",
    description: "A per-session checklist the model keeps and is reminded of before it stops.",
    requires: [],
    plugins: [
      extension.AcpPlanPlugin(plan),
      // The Python module `priv/python/bindings/session/albedo_plugins/checklist.py`, and the
      // host route its calls reach. A static declaration: nothing here runs
      // until the kernel loads the module or calls the route.
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions:,
          python_modules: ["checklist"],
          routes: [
            #("checklist", fn(context: host.Context, method, arguments) {
              route(context, method, arguments)
            }),
          ],
        ),
      ),
      extension.CommandPlugin([add_command()]),
      // A static hook: the host asks it with the session and this
      // extension's handle, so it needs nothing prepared.
      extension.HookPlugin(remind, fn() { Some([]) }),
      extension.MigrationPlugin(extension.column_migration(
        "checklist_completion_order",
        migration.Additive,
        ledger_sql.add_completion_order,
      )),
      extension.MigrationPlugin(extension.column_migration(
        "checklist_reminded",
        migration.Additive,
        ledger_sql.add_reminded,
      )),
      extension.TransferPlugin(transfer.adapter()),
      extension.StatsPlugin(stats.facts),
      extension.CleanPlugin(ledger_sql.delete_session),
    ],
    initialise: extension.schema_initialise(ledger_sql.initialise_schema),
    tables: ledger.tables,
    uses: uses,
  )
}

/// Transfer activation posts a note. Checklist writes invalidate the ACP plan.
const uses = [capability.Inbox, capability.SessionState]

const instructions =
  "This session has a checklist that outlives compaction. Use it for things you must not forget before you finish: a follow-up the person asked for, a check you postponed, a file to revisit. await checklist.add(text) adds an open item and returns it with its id; await checklist.items() lists the items, open ones first; await checklist.check(id) checks one off once it is done, and only the 50 most recently checked items are kept. When you finish what the person asked with items still open, you are shown them once, but not while a job or backgrounded cell will still wake you: check off what is done, and say why anything else stays open. The person can add an item with /checklist."

/// The kernel's `checklist.*` calls, for the calling session only.
fn route(
  context: host.Context,
  method: String,
  arguments: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  use answer <- result.map(
    dispatch(context.storage, context.session, method, arguments)
    |> result.map_error(describe),
  )
  case method {
    "checklist.add" | "checklist.check" -> {
      let _notified =
        context.session_state.state(
          command.ExtensionChanged(
            router.path(router.GetAcpPlan(context.session)),
          ),
        )
      Nil
    }
    _ -> Nil
  }
  answer
}

fn dispatch(
  store: storage.Storage,
  session: String,
  method: String,
  arguments: dynamic.Dynamic,
) -> Result(json.Json, ledger.Error) {
  let invalid = ledger.Invalid("invalid checklist arguments")
  case method {
    "checklist.add" -> {
      use text <- result.try(rpc.args(
        arguments,
        ["text"],
        decode.field("text", decode.string, decode.success),
        invalid,
      ))
      ledger.add(store, session, text) |> result.map(ledger.to_json)
    }
    "checklist.items" -> {
      use _ <- result.try(rpc.fields(arguments, [], invalid))
      ledger.items(store, session)
      |> result.map(json.array(_, ledger.to_json))
    }
    "checklist.check" -> {
      use id <- result.try(rpc.args(
        arguments,
        ["id"],
        decode.field("id", decode.int, decode.success),
        invalid,
      ))
      ledger.check(store, session, id) |> result.map(ledger.to_json)
    }
    _ -> Error(ledger.Invalid("unknown checklist operation"))
  }
}

fn describe(error: ledger.Error) -> #(String, String) {
  case error {
    ledger.Invalid(message) -> #("invalid", message)
    ledger.NotFound -> #("not_found", "no such checklist item in this session")
    ledger.Full -> #(
      "full",
      "this session already has "
        <> int.to_string(ledger.max_open)
        <> " open items; check some off first",
    )
    ledger.Storage(message) -> #("storage", message)
  }
}

/// `/checklist <item>`: the person asks the model to add an item. It submits
/// a turn rather than writing the row itself, because a user-turn command
/// runs before the input is admitted and must not change anything then.
fn add_command() -> command.Command(command.Invocation) {
  command.Command(
    name: "/checklist",
    description: "Ask the model to add an item to this session's checklist, or to review it.",
    arguments: [
      command.Argument("item", "what to add; omit to review", False, []),
    ],
    model_callable: False,
    user_turn: True,
    page: False,
    skill_activation: None,
    run: fn(_context, _caller, arguments) {
      case dict.get(arguments, "item") |> result.map(string.trim) {
        Ok("") | Error(_) ->
          Ok(command.Turn(
            "/checklist",
            "Review this session's checklist with await checklist.items(): check off what is done and tell me what is still open.",
            None,
          ))
        Ok(item) ->
          Ok(command.Turn(
            "/checklist " <> item,
            "Add this to the session checklist with await checklist.add(...), then carry on: "
              <> item,
            None,
          ))
      }
    },
  )
}

/// Keeps a turn going once when the model stops with an open item it has
/// not been reminded of since the person last wrote, listing every open
/// item. A stop with a job or backgrounded cell still to wake the session is
/// not the end of the work, so it waits, and a turn hooks already held is let
/// go, so the reminder never loops.
fn remind(context: hook.Context, event: hook.Event) -> hook.Verdict {
  case event {
    hook.Prompted(human: Some(_), ..) ->
      case ledger.forget_reminders(context.storage, context.session) {
        Ok(Nil) -> hook.proceed
        Error(_) -> note("checklist: reminders could not be reset")
      }
    hook.Stopping(held: 0, awaiting: False, ..) ->
      case ledger.remind(context.storage, context.session) {
        Ok([]) -> hook.proceed
        Ok(open) -> hook.Verdict(..hook.proceed, block: Some(reminder(open)))
        Error(_) -> note("checklist: open items could not be read")
      }
    _ -> hook.proceed
  }
}

fn note(text: String) -> hook.Verdict {
  hook.Verdict(..hook.proceed, notes: [text])
}

fn reminder(open: List(ledger.Item)) -> String {
  let lines =
    list.map(open, fn(item) {
      "- #" <> int.to_string(item.id) <> " " <> item.text
    })
  "Before you finish, these checklist items are still open:\n"
  <> string.join(lines, "\n")
  <> "\nCheck off what is done with await checklist.check(id), and say why anything else stays open."
}

/// The retained checklist in creation order, suitable for a replacement plan.
fn plan(
  store: storage.Storage,
  session: String,
) -> Result(List(json.Json), String) {
  ledger.items(store, session)
  |> result.map(fn(items) {
    items
    |> list.sort(fn(a, b) { int.compare(a.id, b.id) })
    |> list.map(ledger.to_json)
  })
  |> result.replace_error("could not read the session checklist")
}
