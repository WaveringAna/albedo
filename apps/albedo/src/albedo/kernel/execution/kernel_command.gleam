//// `/kernel`: the session command that reports, upgrades, and restarts a
//// session's python kernel, and the client bindings that reach it over HTTP.
//// Every session composes it with the python tool, whatever its selection.

import albedo_sdk/client_api
import albedo_sdk/command
import albedo_wire/common
import albedo_wire_operations as ops
import gleam/dict
import gleam/http.{Post}
import gleam/json
import gleam/option.{None}
import gleam/result
import gleam/string

/// The client bindings of `/kernel`: the session's kernel status, and the
/// upgrade or restart route its `{action}` names.
pub fn bindings() -> List(client_api.Command) {
  [
    client_api.Command(
      "/kernel",
      client_api.Read,
      [],
      client_api.Operation(
        ..client_api.operation(ops.op_get_session),
        path: [#("session_id", common.BindingSession("/id"))],
        query: [#("tail", common.BindingLiteral(json.int(0)))],
        result_schema: json.object([
          #("type", json.string("object")),
          #("required", json.array(["kernel", "cursor"], json.string)),
        ]),
      ),
    ),
    // A slash command has one mutation binding. Keep its stable kernelAction
    // ID and let the form select the upgradeKernel or restartKernel endpoint.
    client_api.Command(
      "/kernel",
      client_api.Mutation,
      [
        common.FormField(
          ..client_api.choice_field("action", True, kernel_actions),
          description: kernel_action_description,
        ),
      ],
      client_api.Operation(
        ..client_api.operation_defaults(
          "kernelAction",
          Post,
          "/sessions/{session_id}/kernel/{action}",
          200,
        ),
        path: [
          #("session_id", common.BindingSession("/id")),
          #("action", common.BindingForm("/action")),
        ],
        result_schema: json.object([
          #("type", json.string("object")),
          #("required", json.array(["old_kernel_id"], json.string)),
        ]),
      ),
    ),
  ]
}

const kernel_actions = ["upgrade", "restart"]

const model_restart_only =
  "the model may only restart a child's or peer's kernel: /kernel restart <session>"

const kernel_action_description =
  "upgrade keeps variables on current code; restart starts an empty kernel"

/// `/kernel` shows whether the session's kernel runs older code than the
/// daemon; `/kernel upgrade` swaps it now, past its live jobs, and
/// `/kernel restart` replaces it with an empty one, or another session's when
/// given one. The model may read the status and restart its own children's and
/// peers' kernels, but not upgrade or restart its own.
pub fn kernel() -> command.Command(command.Invocation) {
  command.Command(
    "/kernel",
    "Show whether this session's python kernel is older than the daemon's bundle or modules, upgrade it now (the namespace carries over, live jobs stop), or restart it (the running turn stops, variables and jobs end). restart <session> restarts another session's kernel; the model may show the status, and restart only its own children's and peers' kernels, e.g. a child whose kernel stopped answering.",
    [
      command.Argument(
        "action",
        kernel_action_description <> ", or omit to show",
        False,
        kernel_actions,
      ),
      command.Argument(
        "session",
        "with restart, the session whose kernel to restart: an id, or a child's or peer's name",
        False,
        [],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: command.Invocation, caller, args) {
      let action = dict.get(args, "action") |> result.unwrap("")
      let session = dict.get(args, "session") |> result.unwrap("")
      case action, session, caller {
        "restart", "", command.UserCall ->
          command.state_json(ctx.state, command.KernelRestart)
          |> result.map_error(command.state_error_text)
        "restart", "", command.ModelCall -> Error(model_restart_only)
        "restart", _, _ ->
          command.state_json(
            ctx.state,
            command.KernelRestartOf(session, caller),
          )
          |> result.map_error(command.state_error_text)
        "", "", _ ->
          command.state_json(ctx.state, command.KernelReport)
          |> result.map_error(command.state_error_text)
        _, _, command.ModelCall -> Error(model_restart_only)
        "upgrade", "", _ ->
          command.state_json(ctx.state, command.KernelUpgrade)
          |> result.map_error(command.state_error_text)
        "", _, _ | "upgrade", _, _ -> Error("only restart takes a session")
        other, _, _ ->
          Error(
            "unknown kernel action "
            <> other
            <> "; available: "
            <> string.join(kernel_actions, ", "),
          )
      }
      |> result.map(command.Data)
    },
  )
}
