//// Trace export: a reviewed, redacted copy of a session's history for
//// download (README.md). A person starts it with `/export`, and a
//// small model that runs on this machine's CPU redacts the copy. Nothing here
//// runs at startup beyond recovering what an earlier daemon left: no model is
//// downloaded and no history is read until asked.

import albedo_ext_export/coordinator
import albedo_ext_export/ledger
import albedo_ext_export/model
import albedo_ext_export/service
import albedo_ext_export/transfer
import albedo_process/actor_call
import albedo_sdk/capability
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/network_context
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/erlang/process
import gleam/http
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "export",
    "Download a reviewed copy of a session with secrets and personal details removed.",
    [],
    [
      extension.SettingsPlugin(settings.declaration(model.section())),
      extension.CommandPlugin([
        command.resource(
          "/export",
          "Save a copy of this session with secrets and personal details removed. A small model on albedo's machine finds them, and you check the copy before saving it.",
        ),
      ]),
      extension.ClientPlugin([
        client_api.Command(
          "/export",
          client_api.Read,
          [],
          client_api.Operation(
            ..client_api.operation_defaults(
              "listExports",
              http.Get,
              "/extensions/export/sessions/{session_id}/exports",
              200,
            ),
            path: [#("session_id", client_api.Session("/id"))],
          ),
        ),
      ]),
      extension.StartupPlugin(start),
      extension.TransferPlugin(transfer.adapter()),
    ],
    fn(setup: extension.Setup) { ledger.initialise(setup.storage) },
    tables: ledger.tables,
    uses:,
  )
}

/// The host capabilities this extension uses: its service reads the
/// history of the session a request names.
const uses = [capability.History]

fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  let home = settings.home()
  use _ <- result.try(recover(host.storage, home))
  use coordinator <- result.map(own(host.storage, home))
  [
    extension.StartedService(
      extension.Service(service.admission, fn(daemon, path, req, _live) {
        service.handle(coordinator, daemon, path, req)
      }),
    ),
  ]
}

/// Fails the exports an earlier daemon left running, and removes every
/// directory that holds no copy to review or download.
fn recover(ledger_store: storage.Storage, home: String) -> Result(Nil, String) {
  use _ <- result.try(ledger.interrupt(ledger_store))
  use owners <- result.map(ledger.owners(ledger_store))
  list.filter_map(owners, fn(owner) {
    case owner.1 {
      True -> Ok(owner.0)
      False -> Error(Nil)
    }
  })
  |> coordinator.prune(home, _)
}

/// Starts the coordinator under an owner process that stops it before the
/// store closes, so a running export cancels its worker on shutdown.
fn own(
  ledger_store: storage.Storage,
  home: String,
) -> Result(process.Subject(coordinator.Message), String) {
  let reply = process.new_subject()
  let owner =
    network_context.spawn_unlinked(fn() {
      process.trap_exits(True)
      case coordinator.start(ledger_store, home) {
        Error(reason) ->
          process.send(
            reply,
            Error("export coordinator: " <> string.inspect(reason)),
          )
        Ok(started) -> serve(ledger_store, started.data, reply)
      }
    })
  let monitor = process.monitor(owner)
  let answer =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("export coordinator owner stopped")
    })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  answer
}

/// Answers `reply` with the running coordinator, then waits for the store to
/// close and shuts it down first.
fn serve(
  ledger_store: storage.Storage,
  running: process.Subject(coordinator.Message),
  reply: process.Subject(Result(process.Subject(coordinator.Message), String)),
) -> Nil {
  let stop = process.new_subject()
  let registered =
    storage.stop_before_close(ledger_store, fn() {
      let done = process.new_subject()
      process.send(stop, done)
      let _stopped = process.receive(done, 10_000)
      Nil
    })
  case registered {
    Error(reason) -> process.send(reply, Error(reason))
    Ok(Nil) -> {
      process.send(reply, Ok(running))
      let closed = process.monitor(storage.owner(ledger_store))
      let done =
        process.new_selector()
        |> process.select_map(stop, Some)
        |> process.select_specific_monitor(closed, fn(_) { None })
        |> process.selector_receive_forever
      let _stopped = actor_call.try_call(running, 8000, coordinator.Shutdown)
      option.map(done, process.send(_, Nil))
      Nil
    }
  }
}
