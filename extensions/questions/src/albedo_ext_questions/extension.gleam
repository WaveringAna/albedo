//// Structured blocking and async questions from agents to the user or to
//// other agents.

import albedo_ext_questions/rpc
import albedo_ext_questions/service
import albedo_ext_questions/stats
import albedo_ext_questions/transfer
import albedo_questions/generated/sql/ledger_sql
import albedo_questions/generated/sql/migrations/settled_via_sql
import albedo_questions/ledger
import albedo_sdk/capability
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/migration
import albedo_sdk/service as http_service
import gleam/json
import gleam/option.{None}

pub fn extension() -> extension.Extension {
  extension.Extension(
    name: "questions",
    description: "Structured blocking and async questions for the user or between agents.",
    requires: [],
    plugins: [
      // A defaulted column: a build without it reads the rows it knows.
      extension.MigrationPlugin(extension.column_migration(
        "questions_settled_via",
        migration.Additive,
        settled_via_sql.add_settled_via,
      )),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions:,
          python_modules: ["questions"],
          routes: [
            #("questions", fn(context: host.Context, method, arguments) {
              rpc.handle(context, method, arguments)
            }),
          ],
        ),
      ),
      extension.CommandPlugin([questions_command()]),
      extension.GlancePlugin(service.sidebar, service.resource_url),
      extension.ServicePlugin(http_service.json(65_536, service.dispatch)),
      extension.TransferPlugin(transfer.adapter()),
      extension.StatsPlugin(stats.facts),
      extension.CleanPlugin(ledger_sql.delete_session),
    ],
    initialise: extension.schema_initialise(ledger_sql.initialise_schema),
    tables: ledger.tables,
    uses:,
  )
}

const uses = [
  capability.Inbox,
  capability.SessionControl,
  capability.Worktrees,
  capability.SessionState,
  capability.Invalidate,
  capability.Sessions,
]

const instructions =
  "You can ask structured questions with predefined options, free-text answers, or blank/skipped answers using `await ask(questions, blocking=True, title=None, to=None)` (or `questions.ask(...)`). Each item in `questions` (1–8 items) is a dict `{question, id?, label?, options?, multi?, recommended?, placeholder?}` where `options` is a list of `{label, description?}` (or `[]` for pure free-text), `multi=True` allows multiple picks, and `recommended` is an optional 0-based index (or list of indices). By default (`blocking=True`), `ask()` ends your turn after this cell and wakes you with `<answers id=\"...\">` once answered; put no dependent work after a blocking `ask()` in the same cell. Pass `blocking=False` (async) to keep working immediately — answers arrive later as `<answers>` at your next step or wake you if you finished; use `await questions.withdraw(id, reason=\"\")` if you resolve an async question yourself, or `await questions.wait(id)` to pause and wait for it. Only top-level sessions may ask the user (`to=None`); subagents must pass `to=\"parent\"` (or a sibling/child/session id) so the parent can answer or decide whether to ask the user. Any session may also pass `to=<agent>` to ask another agent structured questions: the recipient receives `<question-request>` and replies via `await questions.answer(id, {qid: label_or_index_or_list_or_None})` or `await questions.dismiss(id, reason=\"\")`. Call `await questions.get(id)` in Python to read typed `.resolved` (string / list[str] / None) and `.answers` for any settled set, or `await questions.list(status=None, incoming=False)` to inspect sets across compaction. An answer can carry the user's own `.note`, beside a choice or with nothing chosen. A note without a choice is not a yes: read it and act on what it says. To offer the user work that each belongs in its own session, call `await questions.suggest([{name, task, model, description?, effort?, tier?, role?, cwd?, worktree?}], title=\"\")` with 1–6 suggestions. The user picks any of them and the daemon starts each picked session itself with exactly these arguments. No turn of yours runs to start it, so write each `task` as a complete brief for an agent without your context. A picked session works for you, like one from `agents.start`: its questions and its result arrive as mail and wake you, and you tell the user what it found. `name` and `description` are what the user reads. It never blocks: finish your reply and end the turn. You learn what was started or declined from a note at your next turn. The user can also send you a note about a suggestion without starting it, which arrives as their message. A refused call raises `QuestionsError`."

fn questions_command() -> command.Command(command.Invocation) {
  command.Command(
    name: "/questions",
    description: "Open or inspect pending questions in this session.",
    arguments: [],
    model_callable: False,
    user_turn: False,
    page: False,
    skill_activation: None,
    run: fn(ctx: command.Invocation, _caller, _arguments) {
      let _notified =
        ctx.state(command.ExtensionChanged(ledger.session_url(ctx.session)))
      Ok(
        command.Data(
          json.object([#("url", json.string(ledger.session_url(ctx.session)))]),
        ),
      )
    },
  )
}
