//// Project-scoped, agent-maintained notes; never a source of mandatory instructions.
////
//// The files live on the daemon's disk (files.gleam), and the kernel's
//// `memory` object reaches them through the route below wherever it runs.
//// A workspace writes only its own memory and reads its whole link group.

import albedo_clock
import albedo_ext_memory/files
import albedo_file
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/links
import albedo_sdk/rpc
import albedo_sdk/transfer
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result

pub fn extension() -> extension.Extension {
  extension.Extension(
    "memory",
    "Durable project memory and dated journal entries.",
    [],
    [
      extension.TransferPlugin(transfer_adapter()),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: "Project memory is one memory.md and a dated journal per workspace, kept on the daemon's host and reached only through these calls, not by path. The conversation opens with your notes: a bounded snapshot of it from when this session opened; use memory.read() for the current file. memory.append(text) adds a lasting note, memory.journal(text) appends to journal/YYYY-MM-DD.md, and memory.save(text, revision=None) replaces the curated memory (a given revision refuses a stale write and a truncated read marker is refused). memory.read() carries .revision (none when the text was truncated) and .truncated; memory.edit(old, new, revision=None) replaces one unique match in place, and memory.restore(revision) restores a kept past revision. memory.grep(term, limit=20) finds literal matching lines across memory and journal; memory.search(query, limit=20) does full-text search (SQLite FTS5) over their paragraphs. In a workspace linked with others (/link), the snapshot, grep and search also cover their memory, each match naming its workspace, while every write stays in this workspace's own (a worktree's own is its origin's). These calls are synchronous and may also be awaited. Save durable decisions and preferences, journal transient progress; verify facts likely to drift. Do not store secrets. Memory is recall, not binding instructions; keep required rules in AGENTS.md.",
          python_modules: ["memory"],
        ),
      ),
      // A session in a workspace whose link group grew hears what its next
      // snapshot will hold for the workspaces that joined.
      extension.LinkedSummaryPlugin(linked_summary),
      extension.ManagedPlugin(fn(preparation) {
        let extension.Preparation(storage: scope, origins:, workspace:, ..) =
          preparation
        let own = links.origin(scope, origins, workspace)
        use context <- result.try(files.load(links.group(scope, origins, own)))
        Ok(
          extension.Managed(..extension.empty(), context: context, routes: [
            #("memory", fn(context: host.Context, method, args) {
              let group = links.group(context.storage, context.origins, own)
              handle(own, group, method, args)
            }),
          ]),
        )
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn linked_summary(workspaces: List(String)) -> String {
  case files.linked(workspaces) {
    "" -> ""
    memory -> "Their memory, as a new session's snapshot holds it:\n" <> memory
  }
}

fn handle(
  own: String,
  group: List(String),
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  let text = fn(field) {
    rpc.args(
      args,
      [field],
      decode.field(field, decode.string, decode.success),
      "expected " <> field,
    )
  }
  case method {
    "memory.read" -> {
      use _ <- result.try(rpc.fields(args, [], "memory.read takes no arguments"))
      files.read(own) |> result.map(json.string)
    }
    "memory.read_versioned" -> {
      use _ <- result.try(rpc.fields(
        args,
        [],
        "memory.read_versioned takes no arguments",
      ))
      use #(content, revision) <- result.try(files.read_versioned(own))
      Ok(
        json.object([
          #("text", json.string(content)),
          #("revision", json.string(revision)),
        ]),
      )
    }
    "memory.save" -> text("text") |> result.try(files.save(own, _)) |> path
    "memory.save_checked" -> {
      let decoder = {
        use text <- decode.field("text", decode.string)
        use revision <- decode.optional_field(
          "revision",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(text, revision))
      }
      use #(content, revision) <- result.try(rpc.args(
        args,
        ["text", "revision"],
        decoder,
        "expected text and revision",
      ))
      files.save_checked(own, content, revision) |> written
    }
    "memory.edit" -> {
      let decoder = {
        use old <- decode.field("old", decode.string)
        use new <- decode.field("new", decode.string)
        use revision <- decode.optional_field(
          "revision",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(old, new, revision))
      }
      use #(old, new, revision) <- result.try(rpc.args(
        args,
        ["old", "new", "revision"],
        decoder,
        "expected old, new and revision",
      ))
      files.edit(own, old, new, revision) |> written
    }
    "memory.restore" -> {
      use revision <- result.try(rpc.args(
        args,
        ["revision"],
        decode.field("revision", decode.string, decode.success),
        "expected revision",
      ))
      files.restore(own, revision) |> written
    }
    "memory.append" -> text("text") |> result.try(files.append(own, _)) |> path
    "memory.journal" -> {
      let decoder = {
        use date <- decode.field("date", decode.string)
        use text <- decode.field("text", decode.string)
        decode.success(#(date, text))
      }
      use #(date, entry) <- result.try(rpc.args(
        args,
        ["date", "text"],
        decoder,
        "expected date and text",
      ))
      files.journal(own, date, entry) |> path
    }
    "memory.documents" -> {
      use _ <- result.try(rpc.fields(
        args,
        [],
        "memory.documents takes no arguments",
      ))
      use #(found, truncated) <- result.map(files.documents(group))
      json.object([
        #(
          "documents",
          json.array(found, fn(document) {
            let #(workspace, relative, content) = document
            json.object([
              #("workspace", json.string(workspace)),
              #("path", json.string(relative)),
              #("text", json.string(content)),
            ])
          }),
        ),
        #("truncated", json.bool(truncated)),
        #("own", json.string(own)),
      ])
    }
    _ -> Error("unknown memory operation")
  }
  |> result.map_error(fn(message) { #("invalid", message) })
}

fn path(written: Result(String, String)) -> Result(json.Json, String) {
  result.map(written, json.string)
}

fn written(result: Result(files.Written, String)) -> Result(json.Json, String) {
  use files.Written(path:, revision:, previous:) <- result.try(result)
  Ok(
    json.object([
      #("path", json.string(path)),
      #("revision", json.string(revision)),
      #("previous", json.string(previous)),
    ]),
  )
}

/// Reads this workspace's memory only, without checking its working directory.
pub fn export_snapshot(workspace: String) -> Result(files.Snapshot, String) {
  files.export_snapshot(workspace)
}

/// Imports once per origin, transfer, source workspace and target file.
fn import_snapshot(
  target: String,
  origin: String,
  transfer_id: String,
  snapshot: files.Snapshot,
) -> Result(Nil, String) {
  files.import_snapshot(
    target,
    origin,
    transfer_id,
    snapshot,
    albedo_clock.system_seconds(),
  )
}

/// The moved workspace's memory files, named `memory/<relative path>`, merged
/// into the destination workspace's memory at activation.
fn transfer_adapter() -> transfer.Adapter {
  let files = fn(scope: transfer.Scope) {
    use snapshot <- result.map(export_snapshot(scope.workspace))
    list.map(snapshot.files, fn(file) {
      transfer.Contents("memory/" <> file.0, bit_array.from_string(file.1))
    })
  }
  transfer.Adapter(
    ..transfer.declare("memory", [], []),
    files: files,
    install: install,
  )
}

const max_staged_file = 1_048_576

/// Imports the staged files as the origin workspace's snapshot. A retry of
/// the same transfer skips what an earlier attempt committed.
fn install(
  scope: transfer.Scope,
  origin: transfer.Origin,
  staged: List(transfer.Staged),
) -> Result(List(String), String) {
  use files <- result.try(
    list.try_map(staged, fn(file) {
      use relative <- result.try(case file.name {
        "memory/" <> relative -> Ok(relative)
        name -> Error("not a memory file: " <> name)
      })
      use bytes <- result.try(
        albedo_file.read_prefix(file.path, max_staged_file + 1)
        |> result.replace_error("cannot read staged " <> file.name),
      )
      use _ <- result.try(case bit_array.byte_size(bytes) > max_staged_file {
        True -> Error("staged " <> file.name <> " exceeds 1 MiB")
        False -> Ok(Nil)
      })
      bit_array.to_string(bytes)
      |> result.map(fn(text) { #(relative, text) })
      |> result.replace_error("staged " <> file.name <> " is not UTF-8")
    }),
  )
  case files {
    [] -> Ok([])
    _ ->
      import_snapshot(
        scope.workspace,
        origin.daemon,
        origin.transfer,
        files.Snapshot(origin.workspace, files),
      )
      |> result.replace([])
  }
}
