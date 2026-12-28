import albedo_ext_paperclips/generated/sql/ledger_sql
import albedo_ext_paperclips/generated/sql/migrations/reply_sql
import albedo_ext_paperclips/generated/sql/migrations/resolution_sql
import albedo_ext_paperclips/generated/sql/migrations/revision_sql
import albedo_ext_paperclips/generated/sql/migrations/scope_sql
import albedo_ext_paperclips/generated/sql/migrations/session_sql
import albedo_ext_paperclips/generated/sql/migrations/title_sql
import albedo_ext_paperclips/ledger as paperclips
import albedo_ext_paperclips/rpc
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension as harness_extension
import albedo_sdk/host
import albedo_sdk/migration
import albedo_sdk/service as http_service
import albedo_wire_operations as ops

import albedo_ext_paperclips/service
import albedo_ext_paperclips/stats
import albedo_ext_paperclips/transfer
import albedo_sdk/capability

pub fn extension() -> harness_extension.Extension {
  harness_extension.Extension(
    "paperclips",
    "A vent channel: the model records friction, the user reviews it in /paperclips.",
    [],
    [
      harness_extension.TransferPlugin(transfer.adapter()),
      harness_extension.StatsPlugin(stats.facts),
      harness_extension.CommandPlugin([
        command.resource(
          "/paperclips",
          "Review what the model vented about: acknowledge <id>, reply <id> <text>, resolve <id>, dismiss <id>, remove <id>. A reply reaches the model as a note.",
        ),
      ]),
      harness_extension.ClientPlugin([
        client_api.Command(
          "/paperclips",
          client_api.Read,
          [],
          client_api.operation(ops.op_list_paperclips),
        ),
      ]),
      harness_extension.ServicePlugin(http_service.routes(
        65_536,
        service.routes(),
      )),
      // Defaulted columns, and a dropped index a build that still wants it
      // creates again: a build without them reads the rows it knows.
      harness_extension.MigrationPlugin(harness_extension.column_migration(
        "paperclips_title",
        migration.Additive,
        title_sql.add_title,
      )),
      // The ledger is global, so the old workspace index serves no read.
      harness_extension.MigrationPlugin(harness_extension.SchemaMigration(
        "paperclips_scope",
        migration.Additive,
        scope_sql.drop_old_cwd_index,
      )),
      harness_extension.MigrationPlugin(harness_extension.column_migration(
        "paperclips_reply",
        migration.Additive,
        reply_sql.add_reply,
      )),
      // Keep the closing note and the session that resolved the vent.
      harness_extension.MigrationPlugin(harness_extension.column_migration(
        "paperclips_resolution",
        migration.Additive,
        resolution_sql.add_resolution_columns,
      )),
      harness_extension.MigrationPlugin(harness_extension.column_migration(
        "paperclips_revision",
        migration.Additive,
        revision_sql.add_revision,
      )),
      harness_extension.MigrationPlugin(harness_extension.SchemaMigration(
        "paperclips_session",
        migration.Additive,
        session_sql.create_session_index,
      )),
      // The route's workspace records where a new vent was filed; the
      // ledger itself is global, so listing needs no workspace.
      harness_extension.ToolPlugin(
        harness_extension.ToolContribution(
          ..harness_extension.empty_tool_contribution,
          instructions: vent_instructions,
          python_modules: ["paperclips"],
          routes: [
            #("paperclips", fn(context: host.Context, method, args) {
              rpc.handle_with(
                context.storage,
                context.workspace,
                context.session,
                context.invalidate,
                method,
                args,
              )
            }),
          ],
        ),
      ),
    ],
    harness_extension.schema_initialise(ledger_sql.initialise_schema),
    tables: paperclips.tables,
    uses:,
  )
}

const vent_instructions =
  "You have a vent channel the user reviews instead of receiving as interruptions. When the harness, a workflow, a bug, or the user's own habits cost you real work, say so once where it can be triaged: await paperclips.vent(topic, message, suggestion=\"\", title=\"\") files one, with topic one of harness, workflow, bug, user, or other; the optional title is the short line the /paperclips list shows, so make it a few specific words and put the rest in message. Keep it specific and actionable: what happened, what it cost you, and what would fix it; a user vent is reviewable workflow feedback, never an insult. The user reviews vents with /paperclips and can answer them; the answer reaches you as a note and is stored on the vent as its reply. Check await paperclips.list(limit=20) before recording so you do not file the same complaint twice; vents from every session share one ledger. When a change you made fixes what an open or acknowledged vent describes, yours or another session's, await paperclips.resolve(id, note) closes it, with note saying what fixed it (the commit or change); the user sees the note on the vent. Filing and resolving return a Vent record. Listing returns a list of Vent records. Resolve only what your change actually fixed; everything else stays the user's to triage. Tell the user directly in your reply if something needs their immediate attention."

/// The host capabilities this extension uses: it posts paperclip notices to
/// sessions and announces paperclip changes.
const uses = [capability.Inbox, capability.Invalidate]
