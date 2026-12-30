//// Build a scratch database and wait for the driver to request transfer checks.

import albedo/assembly/composition/extensions
import albedo/records/history/conversation
import albedo/records/transfer/codec
import albedo/records/transfer/transfer
import albedo/runtime
import albedo/session/registry
import albedo_env
import albedo_file
import albedo_model
import albedo_sdk/oauth_flows
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn main() -> Nil {
  let assert Some(home) = albedo_env.lookup("ALBEDO_HOME")
  let assert Ok(source) = albedo_file.read(home <> "/marmot-bootstrap.json")
  let addition = {
    use name <- decode.field(0, decode.string)
    use sql <- decode.field(1, decode.string)
    decode.success(#(name, sql))
  }
  let batch = {
    use table <- decode.field(0, decode.string)
    use columns <- decode.field(1, decode.list(addition))
    decode.success(#(table, columns))
  }
  let bindings = {
    use scripts <- decode.field(
      "scripts",
      decode.dict(decode.string, decode.string),
    )
    use additions <- decode.field(
      "additions",
      decode.dict(decode.string, batch),
    )
    decode.success(#(scripts, additions))
  }
  let assert Ok(#(scripts, additions)) = json.parse_bits(source, bindings)
  list.each(dict.to_list(scripts), fn(script) {
    let _ = put_source(#("albedo.marmot.script", script.0), script.1)
    Nil
  })
  list.each(dict.to_list(additions), fn(batch) {
    let _ = put_source(#("albedo.marmot.additions", batch.0), batch.1)
    Nil
  })
  let assert Ok(oauth) = oauth_flows.start()
  let config =
    registry.Config(
      home:,
      token: "",
      idle_ms: 0,
      unload_ms: 0,
      budget_kb: Some(0),
      state_expiry_seconds: 0,
      image_retention_seconds: 0,
      tick_ms: 0,
      oauth:,
      halt: fn() { Nil },
    )
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.sqlite", extensions.declared())
  let quarantined = runtime.quarantined(host)
  let prepared = registry.prepare_storage(config, host)
  let assert [] = quarantined as string.inspect(quarantined)
  let assert Ok(Nil) = prepared as string.inspect(prepared)
  io.println("marmot:schema-ready")
  let command = read_command("")
  let verified = case
    decode.run(command, decode.string),
    decode.run(command, decode.list(decode.int))
  {
    Ok("\n"), _ | _, Ok([10]) -> {
      let sessions = seed_transfer_scope(runtime.ledger(host), home)
      verify_transfer_filters(host, home, sessions)
    }
    _, _ -> {
      let assert Ok(status) = decode.run(command, atom.decoder())
      let assert "eof" = atom.to_string(status)
      Ok(Nil)
    }
  }
  runtime.stop(host)
  let assert Ok(Nil) = verified as string.inspect(verified)
  Nil
}

// A blank line requests verification. EOF stops after schema capture.
@external(erlang, "io", "get_line")
fn read_command(prompt: String) -> Dynamic

@external(erlang, "persistent_term", "put")
fn put_source(key: #(String, String), value: source) -> Dynamic

fn seed_transfer_scope(ledger: store.Store, workspace: String) -> List(String) {
  let sessions = ["marmot-first", "marmot-second"]
  list.each(
    [
      #("marmot-outside", workspace <> "/outside"),
      ..list.map(sessions, fn(id) { #(id, workspace) })
    ],
    fn(example) {
      let #(id, workspace) = example
      let assert Ok(Nil) =
        conversation.create(
          ledger,
          session_info.Info(
            id,
            id,
            workspace,
            "example",
            "example",
            albedo_model.Responses,
            session_info.Idle,
            None,
            None,
            None,
            False,
            None,
            None,
            None,
          ),
        )
    },
  )
  sessions
}

fn verify_transfer_filters(
  host: runtime.Runtime,
  home: String,
  sessions: List(String),
) -> Result(Nil, String) {
  let path = home <> "/marmot-filter.seg"
  store.snapshot(runtime.ledger(host), fn(db) {
    list.try_each(transfer.adapters(runtime.installed(host)), fn(adapter) {
      list.try_each(adapter.tables, fn(table) {
        let exported =
          codec.export(
            table,
            adapter.name,
            db,
            sessions,
            home,
            ["example"],
            path,
            1_048_576,
          )
        albedo_file.delete(path)
        exported
        |> result.try(fn(segment) {
          case
            table.name == "sessions" && segment.rows != list.length(sessions)
          {
            True -> Error("scope returned the wrong number of sessions")
            False -> Ok(Nil)
          }
        })
        |> result.map_error(fn(reason) {
          adapter.name <> "/" <> table.name <> ": " <> reason
        })
      })
    })
  })
}
