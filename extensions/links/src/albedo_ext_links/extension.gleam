//// `/link`: tie this workspace to others that hold the same project, such as
//// one repository checked out on two hosts. Linked workspaces read each
//// other's memory and work items; each keeps writing its own, so a member
//// whose folder is gone loses nothing and unlinking undoes nothing.

import albedo_ext_links/ledger
import albedo_ext_links/legacy
import albedo_ext_links/presence.{type Presence, Gone}
import albedo_ext_links/service
import albedo_ext_links/transfer
import albedo_sdk/capability
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/hosts.{type Hosts}
import albedo_sdk/links
import albedo_sdk/migration
import albedo_sdk/service as http_service
import albedo_wire/common
import albedo_wire_operations as ops
import gleam/list
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "links",
    "Workspaces linked into one project share memory and work items.",
    [],
    [
      extension.MigrationPlugin(
        extension.DataMigration(
          "links.inherit_worktree_groups",
          migration.Additive,
          fn(context) { ledger.migrate(context.storage, context.origins) },
        ),
      ),
      extension.FollowPlugin(fn(context, change) {
        case change {
          follow.WorktreeCreated | follow.WorktreeRemoved(..) ->
            legacy.reconcile(context.db, context.origins)
            |> result.map(fn(_) { Nil })
          follow.Forked(..) | follow.Truncated(..) -> Ok(Nil)
        }
      }),
      extension.TransferPlugin(transfer.adapter()),
      extension.CommandPlugin([
        command.resource(
          "/link",
          "Show the workspaces linked with this one, or change them: add <workspace>, remove <workspace>. Linked workspaces share memory and work items; each keeps its own, so removing one loses nothing.",
        ),
      ]),
      extension.ClientPlugin([
        client_api.Command(
          "/link",
          client_api.Read,
          [],
          client_api.Operation(
            ..client_api.operation(ops.op_get_link_group),
            // Keep the command's published catalog ID.
            id: "listLinks",
            query: [#("workspace", common.BindingSession("/workspace"))],
          ),
        ),
      ]),
      extension.ServicePlugin(http_service.routes(65_536, service.routes())),
      extension.ManagedPlugin(fn(preparation) {
        Ok(
          extension.Managed(
            ..extension.empty(),
            context: context(
              preparation.hosts,
              links.explicit_group(
                preparation.storage,
                preparation.origins,
                preparation.workspace,
              ),
            ),
          ),
        )
      }),
    ],
    extension.storage_initialise(ledger.initialise),
    tables: ledger.tables,
    uses:,
  )
}

/// What the model is told about the group it works in; nothing alone. A
/// session opening must not wait on a host, so only a recent probe tells
/// whether a remote member's folder is gone.
fn context(reach: Hosts, group: List(String)) -> String {
  case group {
    [_] | [] -> ""
    [_, ..linked] ->
      "This workspace is linked with "
      <> string.join(
        list.map2(linked, presence.presences(reach, linked, 0), describe),
        ", ",
      )
      <> ": the same project in other places. memory and the work ledger "
      <> "read across all of them, and what you write is filed in this "
      <> "workspace. A work item says where it was filed (its workspace field)."
  }
}

fn describe(member: String, presence: Presence) -> String {
  case presence {
    Gone -> member <> " (its folder is gone)"
    _ -> member
  }
}

/// The host capabilities this extension uses: it lists sessions to link, tells
/// linked sessions, announces link changes, and checks members' folders and
/// hosts.
const uses = [
  capability.Hosts,
  capability.Inbox,
  capability.Invalidate,
  capability.Sessions,
]
