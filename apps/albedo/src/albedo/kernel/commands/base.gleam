//// The harness base: the python tool, the kernel's `cells`,
//// `user_shell_output` and `session` host routes, the `/kernel` command and
//// its client bindings, and the remote-place context. Every session composes
//// it ahead of its selected extensions, so every extension may rely on the
//// kernel and its bindings. It is not installed or selectable: no extension
//// selection adds or removes it.
////
//// It is built as an `extension.Extension` value only so that composition
//// scopes its tools and routes like any other contribution. Its name stays
//// `python`, the owner the python extension had, so client command ids, the
//// transfer adapter (`kernel/transfer`) and saved selections that name it keep
//// their meaning.

import albedo/kernel/commands/cells
import albedo/kernel/commands/python_tool
import albedo/kernel/execution/kernel_command
import albedo/kernel/execution/place
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/host

/// The owner name of the base's contributions. No installed extension may
/// take it, and a selection that names it is satisfied and changes nothing.
pub const name = "python"

pub fn contribution() -> extension.Extension {
  extension.Extension(
    name,
    "A persistent Python namespace with saved cell recovery.",
    [],
    [
      extension.CommandPlugin([kernel_command.kernel()]),
      extension.ClientPlugin(kernel_command.bindings()),
      extension.ContextPlugin(place.context),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: python_tool.instructions,
          tools: [python_tool.tool()],
          routes: [
            #("cells", fn(context: host.Context, method, args) {
              cells.handle(
                context.storage,
                context.inbox,
                context.session,
                context.session_state,
                method,
                args,
              )
            }),
            #("user_shell_output", python_tool.read_shell_output),
            #("session", fn(context: host.Context, method, args) {
              cells.session(context.workspace, context.session, method, args)
            }),
          ],
        ),
      ),
    ],
    // The kernel's tables, cleanup and startup reconciliation are the
    // runtime's.
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

/// The host capabilities the base uses: it posts kernel notices, reads and
/// changes session state, and reads the session's shell output.
const uses = [
  capability.Inbox,
  capability.SessionState,
  capability.ShellOutput,
]
