//// Parser-based tests for `albedo_dynamic_atom`: dynamic `atom.create`
//// calls, pipes, captures, value references, and `erlang:{binary,list}_to_atom`
//// bindings are refused outside explicit bounded VM-lifetime `edges`, which
//// are verified by `--check-allowlists`.

import albedo_lint/index
import albedo_lint/rules/safety/dynamic_atom
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "apps/albedo/src/albedo/session/fixture.gleam"

const sdk = "packages/albedo_sdk/src/albedo_sdk/fixture.gleam"

const ext = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // Literal atom.create calls and pipes are allowed across qualified, aliased,
  // and unqualified imports, and atom.get is always allowed.
  check(
    root,
    daemon,
    "import gleam/erlang/atom
pub fn ok(name: String) {
  let _ = atom.create(\"ok\")
  let _ = atom.create(from: \"ok\")
  let _ = \"ok\" |> atom.create
  let _ = \"ok\" |> atom.create(_)
  let _ = \"ok\" |> atom.create |> atom.to_string
  atom.get(name)
}
",
    0,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom as a
pub fn ok(name: String) {
  let _ = a.create(\"ok\")
  let _ = \"ok\" |> a.create
  a.get(name)
}
",
    0,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom.{create}
pub fn ok() {
  let _ = create(\"ok\")
  \"ok\" |> create
}
",
    0,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom.{create as mk}
pub fn ok() {
  let _ = mk(\"ok\")
  \"ok\" |> mk(_)
}
",
    0,
  )

  let selectors =
    "import gleam/erlang/atom.{type Atom as Tag} as beam
type Item { OsPid }
@external(erlang, \"erlang\", \"port_info\")
fn info(port: a, item: Item) -> Tag
@external(erlang, \"erlang\", \"port_info\")
fn all(port: a) -> List(Tag)
"
  check(root, sdk, selectors, 0)
  check(
    root,
    sdk,
    selectors
      <> "@external(erlang, \"erlang\", \"process_info\")\nfn bad(pid: a, items: List(Tag)) -> a\n",
    1,
  )
  check(
    root,
    sdk,
    selectors
      <> "@external(erlang, \"erlang\", \"port_info\")\nfn bad(port: a, item: beam.Atom) -> a\n",
    1,
  )

  // Non-literal calls, pipes, captures, and value references are flagged
  // across daemon, SDK, and extension sources.
  let dynamic_call =
    "import gleam/erlang/atom\npub fn bad(name: String) { atom.create(name) }\n"
  check(root, daemon, dynamic_call, 1)
  check(root, sdk, dynamic_call, 1)
  check(root, ext, dynamic_call, 1)

  check(
    root,
    daemon,
    "import gleam/erlang/atom\npub fn bad(name: String) { atom.create(\"a\" <> name) }\n",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom\npub fn bad(name: String) { atom.create(from: name) }\n",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom\npub fn bad(name: String) { name |> atom.create }\n",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom\npub fn bad(name: String) { name |> atom.create(_) }\n",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom\nimport gleam/string\npub fn bad() { \"ok\" |> string.lowercase |> atom.create }\n",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom\npub fn bad() { atom.create(_) }\n",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom\nimport gleam/list\npub fn bad(names) { list.map(names, atom.create) }\n",
    1,
  )

  // Aliased and unqualified imports are caught too, including shorthand fields
  // and record update shorthands.
  check(
    root,
    daemon,
    "import gleam/erlang/atom as a
pub fn bad(name: String) {
  let _ = a.create(name)
  let _ = name |> a.create
  let _ = a.create(_)
  a.create
}
",
    4,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom.{create}
pub type Box { Box(create: fn(String) -> atom.Atom) }
pub fn bad(name: String, box: Box) {
  let _ = create(name)
  let _ = name |> create
  let _ = create(_)
  let _ = Box(create:)
  Box(..box, create:)
}
",
    5,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom.{create as mk}
pub fn bad(name: String) {
  let _ = mk(name)
  name |> mk
}
",
    2,
  )
  // Discarded module alias does not register `atom` as a qualifier.
  check(
    root,
    daemon,
    "import gleam/erlang/atom as _
import other/atom
pub fn ok(name: String) { atom.create(name) }
",
    0,
  )

  // Positions glinter's expression visitors skip: assert messages, let assert
  // messages, bit-array size options, echo messages, and constants.
  check(
    root,
    daemon,
    "import gleam/erlang/atom
pub const maker = atom.create
pub fn bad(ok, res, name: String) {
  assert ok as atom.to_string(atom.create(name))
  let assert Ok(_) = res as atom.to_string(atom.create(name))
  let _ = <<1:size(atom.create(name))>>
  echo ok as atom.to_string(atom.create(name))
}
",
    5,
  )

  // Local variable shadowing suppresses unqualified imports (without leaking
  // past blocks or hiding RHS references), and local record types with a
  // `create` field suppress qualified record accesses, while non-record locals
  // sharing the qualifier still fall back to the module and are flagged.
  check(
    root,
    daemon,
    "import gleam/erlang/atom.{create}
pub fn shadowed_param(create: fn(String) -> Int, name: String) {
  create(name)
}
pub fn shadowed_let(name: String) {
  let create = fn(s) { s }
  create(name)
}
pub fn shadowed_fn_and_case(res, name: String) {
  let f = fn(create) { create(name) }
  let _ = case res {
    Ok(create) -> create(name)
    Error(_) -> f(fn(s) { s })
  }
  use create <- apply(fn(s) { s })
  create(name)
}
fn apply(v, next) { next(v) }
",
    0,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom.{create}
pub fn block_scope(name: String) {
  let _ = {
    let create = fn(s) { s }
    create(name)
  }
  let create = create
  create(name)
}
",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom
type Maker { Maker(create: fn(String) -> Int) }
pub fn ok(atom: Maker, name: String) {
  let _ = atom.create(name)
  let a = Maker(create: fn(_) { 1 })
  let atom = a
  atom.create(name)
}
",
    0,
  )
  // A sibling variant without `create` has no `.create` accessor, so Gleam
  // resolves `atom.create(name)` to the imported module (both for `let atom =
  // Missing` and for an unknown-variant parameter `atom: Partial`).
  check(
    root,
    daemon,
    "import gleam/erlang/atom
type Partial {
  Maker(create: fn(String) -> Int)
  Missing
}
pub fn run(name: String) {
  let atom = Missing
  #(atom == Missing, atom.create(name))
}
pub fn param(atom: Partial, name: String) {
  #(atom == Missing, atom.create(name))
}
",
    2,
  )
  check(
    root,
    daemon,
    "import gleam/erlang/atom
pub fn still_module(atom: Int, name: String) {
  #(atom, atom.create(name))
}
",
    1,
  )

  // Raw Erlang externals: binary_to_atom and list_to_atom are flagged;
  // binary_to_existing_atom is allowed.
  let bin_ext =
    "@external(erlang, \"erlang\", \"binary_to_atom\")\nfn raw(name: BitArray) -> a\n"
  let list_ext =
    "@external(erlang, \"erlang\", \"list_to_atom\")\nfn raw(name: a) -> b\n"
  let existing_ext =
    "@external(erlang, \"erlang\", \"binary_to_existing_atom\")\nfn raw(name: BitArray) -> a\n"
  check(root, daemon, bin_ext, 1)
  check(root, sdk, bin_ext, 1)
  check(root, ext, list_ext, 1)
  check(root, daemon, existing_ext, 0)

  // Reviewed edges allow only their listed targets and refuse unlisted ones.
  check(
    root,
    "apps/albedo/src/albedo/observation/inspection.gleam",
    dynamic_call,
    0,
  )
  check(root, "apps/albedo/src/albedo/observation/inspection.gleam", bin_ext, 1)
  // Custom edges match exact module paths (not child prefixes).
  let custom_edges = [
    #("albedo/session/fixture", [dynamic_atom.AtomCreate], "fixture"),
  ]
  check_with(root, custom_edges, daemon, dynamic_call, 0)
  check_with(
    root,
    custom_edges,
    "apps/albedo/src/albedo/session/fixture/child.gleam",
    dynamic_call,
    1,
  )

  // Test files are exempt.
  check(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    dynamic_call,
    0,
  )
  check(
    root,
    "packages/albedo_sdk/test/albedo_sdk/fixture_test.gleam",
    bin_ext,
    0,
  )
  check(
    root,
    "extensions/demo/test/albedo_ext_demo/fixture_test.gleam",
    list_ext,
    0,
  )

  // Twin-file safety: an identical file in an edge module or test/ never hides
  // a finding in another src/ module.
  check_pair(
    root,
    "apps/albedo/src/albedo/observation/inspection.gleam",
    daemon,
    dynamic_call,
    1,
  )
  check_pair(
    root,
    "apps/albedo/src/albedo/lifecycle/standby.gleam",
    daemon,
    bin_ext,
    1,
  )
  check_pair(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    dynamic_call,
    1,
  )

  // Stale edge entries, unreadable files, and parse errors are reported
  // distinctly, and shadowed local bindings do not keep an AtomCreate edge
  // alive.
  let stale_root = root <> "/stale"
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/lifecycle/boot_code.gleam",
      list_ext,
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/lifecycle/standby.gleam",
      "pub fn (\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/observation/inspection.gleam",
      "import gleam/erlang/atom.{create}\npub fn ok(create: fn(String) -> Int, s: String) { create(s) }\n",
    )
  let unreadable_dir =
    stale_root <> "/apps/albedo/src/albedo/session/unreadable.gleam"
  let assert Ok(_) = simplifile.create_directory_all(unreadable_dir)
  use stale_index <- index.scoped(stale_root)
  let problems =
    dynamic_atom.stale_edges(stale_index, [
      #(
        "albedo/lifecycle/boot_code",
        [dynamic_atom.AtomCreate, dynamic_atom.ListToAtom],
        "boot",
      ),
      #("albedo/lifecycle/standby", [dynamic_atom.BinaryToAtom], "broken"),
      #("albedo/observation/inspection", [dynamic_atom.AtomCreate], "shadowed"),
      #("albedo/session/unreadable", [dynamic_atom.AtomCreate], "unreadable"),
      #("albedo/session/missing", [dynamic_atom.BinaryToAtom], "missing"),
    ])
  let assert True =
    problems
    == [
      dynamic_atom.UnreadableFile(
        "apps/albedo/src/albedo/session/unreadable.gleam",
        simplifile.Eisdir,
      ),
      dynamic_atom.ParseError("apps/albedo/src/albedo/lifecycle/standby.gleam"),
      dynamic_atom.StaleEdge(
        "albedo/lifecycle/boot_code",
        dynamic_atom.AtomCreate,
      ),
      dynamic_atom.StaleEdge(
        "albedo/observation/inspection",
        dynamic_atom.AtomCreate,
      ),
      dynamic_atom.StaleEdge(
        "albedo/session/missing",
        dynamic_atom.BinaryToAtom,
      ),
    ]
  let assert True =
    string.contains(
      dynamic_atom.describe_stale(dynamic_atom.StaleEdge(
        "albedo/lifecycle/boot_code",
        dynamic_atom.AtomCreate,
      )),
      "dynamic_atom.gleam",
    )
  let assert True =
    !string.contains(
      dynamic_atom.describe_stale(dynamic_atom.ParseError(
        "apps/albedo/src/albedo/lifecycle/standby.gleam",
      )),
      "Delete it",
    )
  let assert True =
    !string.contains(
      dynamic_atom.describe_stale(dynamic_atom.UnreadableFile(
        "apps/albedo/src/albedo/session/unreadable.gleam",
        simplifile.Eisdir,
      )),
      "Delete it",
    )
  Nil
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(dynamic_atom.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_with(
  root: String,
  edges: List(#(String, List(dynamic_atom.Target), String)),
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(dynamic_atom.rule_with(indexed, edges), module, source)
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_pair(
  root: String,
  exempt_path: String,
  checked_path: String,
  source: String,
  count: Int,
) -> Nil {
  let exempt_file = write_fixture(root, exempt_path, source)
  let checked_file = write_fixture(root, checked_path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(dynamic_atom.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(exempt_file)
  let assert Ok(_) = simplifile.delete(checked_file)
  assert_count(checked_path, errors, count)
}

fn write_fixture(root: String, path: String, source: String) -> String {
  case string.split(path, "/") {
    [workspace, package, ..]
      if workspace == "apps"
      || workspace == "packages"
      || workspace == "extensions"
    -> {
      let package_dir = root <> "/" <> workspace <> "/" <> package
      let assert Ok(_) = simplifile.create_directory_all(package_dir)
      let assert Ok(_) =
        simplifile.write(
          package_dir <> "/gleam.toml",
          "name = \"" <> package <> "\"\n",
        )
      Nil
    }
    _ -> Nil
  }
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  file
}

fn assert_count(path: String, errors: List(rule.RuleError), count: Int) -> Nil {
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}
