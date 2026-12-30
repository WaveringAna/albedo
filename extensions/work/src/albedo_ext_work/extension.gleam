import albedo_ext_work/generated/sql/ledger_sql
import albedo_ext_work/ledger as work
import albedo_ext_work/migrations/cwd
import albedo_ext_work/rpc
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension as harness_extension
import albedo_sdk/follow
import albedo_sdk/host
import albedo_sdk/migration
import albedo_sdk/service as http_service
import albedo_wire/common
import albedo_wire_operations as ops

import albedo_ext_work/service
import albedo_ext_work/transfer
import albedo_sdk/capability

pub fn extension() -> harness_extension.Extension {
  harness_extension.Extension(
    "work",
    "A durable revision-checked work ledger shared by humans and agents.",
    [],
    [
      harness_extension.TransferPlugin(transfer.adapter()),
      harness_extension.CommandPlugin([
        command.resource(
          "/work",
          "Show the shared work ledger, or change it: add <title>, edit <id> <title>, status <id> <status>, remove <id>. The agent is told about every change.",
        ),
      ]),
      harness_extension.ClientPlugin([
        client_api.Command(
          "/work",
          client_api.Read,
          [],
          client_api.Operation(..client_api.operation(ops.op_list_work), query: [
            #("workspace", common.BindingSession("/workspace")),
          ]),
        ),
      ]),
      harness_extension.GlancePlugin(service.sidebar, service.resource_url),
      harness_extension.ServicePlugin(http_service.routes(
        65_536,
        service.routes(),
      )),
      // A defaulted column and an index: a build without them reads the
      // rows it knows.
      harness_extension.MigrationPlugin(harness_extension.SchemaMigration(
        "work_cwd",
        migration.Additive,
        cwd.apply,
      )),
      harness_extension.CleanPlugin(work.forget_session),
      harness_extension.FollowPlugin(fn(context, change) {
        case change {
          follow.WorktreeRemoved(workspace, path, origin) ->
            work.reattribute_workspace(context.db, workspace, path, origin)
          follow.Forked(..) | follow.Truncated(..) | follow.WorktreeCreated ->
            Ok(Nil)
        }
      }),
      harness_extension.ToolPlugin(
        harness_extension.ToolContribution(
          ..harness_extension.empty_tool_contribution,
          instructions: "Humans and agents share this revision-checked work ledger; every call is async. await work.list(after=0, limit=50), work.get(id), work.create(title, notes=\"\", parent=None), work.update(id, revision=, title=, notes=, status=, sessions=), and work.delete(id, revision=) return item records: item.id and item[\"id\"] both work, and so do revision, status, title, notes, parent, and sessions. Pass one session id or agent handle or a list of them in sessions. This replaces the group. Omit sessions to keep the group or pass [] to unassign everyone. Deleting a session deletes the item only if it was the sole assignee. Status is open, active, blocked, done, or cancelled. Pass the revision you last read; a stale one raises WorkError, so get the item again. Keep execution status separate from work status. People can edit the ledger with /work. The session they edit from gets a note.",
          python_modules: ["work"],
          routes: [
            #("work", fn(context: host.Context, method, args) {
              rpc.handle_with(
                context.storage,
                context.origins,
                context.workspace,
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
    tables: work.tables,
    uses:,
  )
}

/// The host capabilities this extension uses: it posts work notices to sessions
/// and announces work changes.
const uses = [capability.Inbox, capability.Invalidate]
