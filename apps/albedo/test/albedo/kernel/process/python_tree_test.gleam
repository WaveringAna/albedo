//// The saved Python trees a kernel can fall back to, and the claims that
//// keep a running kernel's tree on disk.
////
//// A kernel imports from its tree, and its jobs run that tree's shims, for
//// as long as they live: pruning a claimed tree breaks a running kernel,
//// and pruning without bound fills the home. E2E saves one tree per boot
//// and cannot interleave claims, releases, and saves, so this replays
//// generated histories on a temporary root. Which unclaimed trees are the
//// newest depends on modification times a test cannot place within a
//// second, so the checks are what holds whatever the order: the tree just
//// saved stays, every claimed tree stays, and at most four others do.

import albedo/platform/host/python_tree
import albedo_file
import albedo_file/info as file_info
import albedo_property
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/charlist
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

type Op {
  /// A fresh kernel booted cleanly from source tree `tree`: save it.
  Save(tree: Int)
  /// A kernel with run directory `run` claims saved tree `tree`.
  Claim(tree: Int, run: Int)
  /// The daemon confirmed run `run`'s kernel and jobs gone.
  Release(run: Int)
}

fn op() -> Generator(Op) {
  let tree = qcheck.bounded_int(0, 8)
  let run = qcheck.bounded_int(0, 2)
  qcheck.from_weighted_generators(#(6, qcheck.map(tree, Save)), [
    #(3, qcheck.map2(tree, run, Claim)),
    #(2, qcheck.map(run, Release)),
  ])
}

@external(erlang, "os", "cmd")
fn os_cmd(command: charlist.Charlist) -> charlist.Charlist

fn shell(command: String) -> Nil {
  let _ = os_cmd(charlist.from_string(command))
  Nil
}

fn scratch() -> String {
  let dir =
    "/tmp/albedo-python-tree-" <> int.to_string(int.random(1_000_000_000))
  shell("mkdir -p " <> dir)
  dir
}

fn write(path: String, text: String) -> Nil {
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) =
    albedo_file.write_private(path, bit_array.from_string(text))
  Nil
}

pub fn a_checkout_rejects_its_stale_uv_interpreter_until_resynced_test() -> Nil {
  let dir = scratch()
  use <- defer(fn() { shell("rm -rf " <> dir) })
  let script = dir <> "/albedo_kernel.py"
  let interpreter = dir <> "/.venv/bin/python"
  let config = dir <> "/.venv/pyvenv.cfg"
  write(dir <> "/pyproject.toml", "[project]\nrequires-python = \">=3.15\"\n")
  write(script, "pass")
  write(interpreter, "")
  write(config, "implementation = CPython\nversion_info = 3.14.10\n")
  let assert Error(python_tree.Unavailable(reason)) =
    python_tree.local_paths_in(script, None)
  assert string.contains(reason, "uv sync --locked --project python")

  write(config, "implementation = CPython\nversion_info = 3.15.2\n")
  assert python_tree.local_paths_in(script, None) == Ok(#(interpreter, script))
}

/// Source trees, each with its own bridge, by their bundle digests.
fn sources(dir: String) -> Dict(Int, #(String, String)) {
  [0, 1, 2, 3, 4, 5, 6, 7, 8]
  |> list.map(fn(tree) {
    let source = dir <> "/src-" <> int.to_string(tree)
    write(
      source <> "/albedo_bridge.py",
      "# tree " <> int.to_string(tree) <> "\n",
    )
    write(source <> "/albedo_kernel.py", "pass\n")
    let assert Some(bundle) = python_tree.digest(source)
    #(tree, #(source, bundle))
  })
  |> dict.from_list
}

/// The saved trees on disk, by bundle digest.
fn saved(root: String) -> Set(String) {
  case file_info.list(root) {
    Ok(names) ->
      names
      |> list.filter(fn(name) {
        string.length(name) == 64
        && albedo_file.is_regular(root <> "/" <> name <> "/albedo_bridge.py")
      })
      |> set.from_list
    Error(_) -> set.new()
  }
}

fn run_dir(run: Int) -> String {
  "/nowhere/runs/run-" <> int.to_string(run)
}

pub fn saving_spares_the_newest_and_claimed_trees_and_keeps_four_others_test() -> Nil {
  let dir = scratch()
  let trees = sources(dir)
  use <- defer(fn() { shell("rm -rf " <> dir) })
  use ops <- albedo_property.run(
    20,
    qcheck.generic_list(op(), qcheck.bounded_int(8, 30)),
  )
  let root = dir <> "/root-" <> int.to_string(int.random(1_000_000_000))
  let _ =
    list.fold(ops, dict.new(), fn(claims: Dict(Int, String), op) {
      let before = saved(root)
      let held = set.from_list(dict.values(claims))
      case op {
        Save(tree) -> {
          let assert Ok(#(source, bundle)) = dict.get(trees, tree)
          let assert Ok(Nil) = python_tree.save_in(root, source, bundle)
          let after = saved(root)
          assert set.contains(after, bundle)
            as string.inspect(#("not saved", ops))
          // Only unclaimed trees older than this one may go.
          assert set.is_subset(set.intersection(before, held), after)
            as string.inspect(#("pruned a claimed tree", ops))
          let others = fn(trees: Set(String)) {
            set.difference(trees, set.insert(held, bundle)) |> set.size
          }
          assert others(after) == int.min(4, others(before))
            as string.inspect(#("kept", others(before), others(after), ops))
          claims
        }
        Claim(tree, run) -> {
          let assert Ok(#(_, bundle)) = dict.get(trees, tree)
          let claimed =
            python_tree.claim_in(
              root,
              root <> "/" <> bundle <> "/albedo_bridge.py",
              run_dir(run),
            )
          case set.contains(before, bundle), claimed {
            // A run claims the tree it starts from, replacing its last.
            True, Ok(Nil) -> dict.insert(claims, run, bundle)
            False, Error(_) -> claims
            _, _ ->
              panic as string.inspect(#(
                  "claim",
                  set.contains(before, bundle),
                  claimed,
                  ops,
                ))
          }
        }
        Release(run) -> {
          python_tree.release_in(root, run_dir(run))
          dict.delete(claims, run)
        }
      }
    })
  shell("rm -rf " <> root)
}

fn defer(cleanup: fn() -> Nil, body: fn() -> a) -> a {
  let result = body()
  cleanup()
  result
}
