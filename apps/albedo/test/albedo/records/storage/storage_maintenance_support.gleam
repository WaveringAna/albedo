//// Deterministic effect gates for helper lifetime tests; never shipped.

import albedo/lifecycle/server
import albedo/records/storage/accounting/storage_cli
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/io

/// Says the gate is reached: on stdout when there is no `path`, else by
/// writing this process's OS pid to `path`.
fn signal(operation: String, path: String) -> Nil {
  case path {
    "" -> io.println("{\"working\":\"" <> operation <> "\"}")
    _ -> {
      let pid = charlist.to_string(getpid())
      assert write_file(path, pid <> "\n") == atom.to_dynamic(atom.create("ok"))
    }
  }
}

@external(erlang, "os", "getpid")
fn getpid() -> charlist.Charlist

@external(erlang, "file", "write_file")
fn write_file(path: String, contents: String) -> Dynamic

pub fn main() -> Nil {
  let assert [operation, home, path] = storage_cli.arguments()
  storage_cli.maintain(
    home,
    server.claim_home,
    fn(file) {
      case operation {
        "delete" -> gate(operation, path)
        _ -> Nil
      }
      storage_cli.remove(file)
    },
    fn(file) {
      case operation {
        "vacuum" -> gate(operation, path)
        _ -> Nil
      }
      storage_cli.vacuum(file)
    },
  )
  |> storage_cli.finish
}

fn gate(operation: String, path: String) -> Nil {
  signal(operation, path)
  process.sleep_forever()
}
