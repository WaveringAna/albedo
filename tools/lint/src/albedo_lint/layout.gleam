//// Where the lint finds albedo's code: which project a file belongs to, the
//// module it defines, and the extension that owns it. Rules and the index
//// decide by module path through these functions, never by a fixed file
//// path, so a module moved into a workspace package with its name kept is
//// still found and still checked (robot-docs/gleam-lint.md, "Code in
//// workspace packages").

import gleam/list
import gleam/result
import gleam/string

/// The directories under the project root that hold one Gleam project per
/// subdirectory, each with a `gleam.toml`.
pub const workspaces = ["apps", "packages", "extensions"]

/// The module that installs every extension. It is the only core module that
/// may import an extension's top module, and it calls their constructors.
const registry = "albedo/assembly/composition/extensions"

/// The SDK package's top module. Its other modules sit under it, as
/// `albedo_sdk/<name>`.
const sdk = "albedo_sdk"

/// The name prefix of an extension package, `albedo_ext_<directory>`, and of
/// its modules once they take the package's name.
pub const extension_package = "albedo_ext_"

/// The libraries several extensions share (robot-docs/workspace-packages.md,
/// "Layers"). Each is a workspace package whose modules sit under its name,
/// such as `albedo_lcm/graph`. A library is not an extension: it builds no
/// extension, declares no capability, and any extension may import it.
const libraries = [
  "albedo_lcm",
  "albedo_models_dev",
  "albedo_opencode",
  "albedo_questions",
  "albedo_rolling",
]

/// The extension directory that owns the tables a library creates: the one
/// whose extension the library's `storage.owned_by` names, and which
/// declares the library's `tables` in its constructor. The table rules read
/// the library's SQL and `tables` as that directory's. A library missing
/// here may name no table.
const library_tables = [
  #("albedo_lcm", "lcm"),
  #("albedo_questions", "questions"),
  #("albedo_rolling", "rolling"),
]

/// The module path a first-party source file defines: `src/a/b.gleam` and
/// `packages/<name>/src/a/b.gleam` both define `a/b`. An Erlang file is
/// named the same way, `src/a/c.erl` as `a/c`. A test, or a file outside
/// every project's `src/`, defines none.
pub fn module_of(path: String) -> Result(String, Nil) {
  module_within(path, workspaces)
}

/// The module path any first-party source file defines, including tooling
/// packages under `tools/*/src/`.
pub fn any_source_module_of(path: String) -> Result(String, Nil) {
  module_within(path, ["tools", ..workspaces])
}

fn module_within(
  path: String,
  allowed_workspaces: List(String),
) -> Result(String, Nil) {
  use within <- result.try(case string.split(path, "/") {
    ["src", ..rest] -> Ok(rest)
    [workspace, _, "src", ..rest] ->
      case list.contains(allowed_workspaces, workspace) {
        True -> Ok(rest)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  })
  let joined = string.join(within, "/")
  case
    string.ends_with(joined, ".gleam"),
    string.ends_with(joined, ".erl") || string.ends_with(joined, ".sql"),
    string.ends_with(joined, ".sql.inc")
  {
    True, _, _ -> Ok(string.drop_end(joined, 6))
    _, True, _ -> Ok(string.drop_end(joined, 4))
    _, _, True -> Ok(string.drop_end(joined, 8))
    _, _, _ -> Error(Nil)
  }
}

/// Whether `path` is first-party source rather than a test: a module under
/// albedo's `src/` or a workspace package's.
pub fn is_source(path: String) -> Bool {
  result.is_ok(module_of(path))
}

/// The workspace package directory a path is inside, such as
/// `packages/albedo_clock`, with the package's own directory name.
pub fn package_of(path: String) -> Result(#(String, String), Nil) {
  case string.split(path, "/") {
    [workspace, name, _, ..] ->
      case list.contains(workspaces, workspace) {
        True ->
          Ok(
            #(workspace <> "/" <> name, case workspace {
              "extensions" -> extension_package <> name
              _ -> name
            }),
          )
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The extension a source file belongs to. Every source of an extension
/// package `albedo_ext_<name>` belongs to `<name>`, its Erlang bindings
/// included; any other source belongs to the extension its module path
/// names (`extension_of_module`).
pub fn extension_of(path: String) -> Result(String, Nil) {
  use module <- result.try(module_of(path))
  case package_of(path) {
    Ok(#(_, name)) ->
      case string.starts_with(name, extension_package) {
        True -> Ok(string.drop_start(name, string.length(extension_package)))
        False -> extension_of_module(module)
      }
    Error(Nil) -> extension_of_module(module)
  }
}

/// The extension a module belongs to by its name: `<name>` for
/// `albedo_ext_<name>` and the modules under it.
pub fn extension_of_module(module: String) -> Result(String, Nil) {
  let top = string.split(module, "/") |> list.first |> result.unwrap("")
  case string.starts_with(top, extension_package) {
    True -> Ok(string.drop_start(top, string.length(extension_package)))
    False -> Error(Nil)
  }
}

/// The shared library a module belongs to by its name: `<library>` for the
/// module `<library>` and the modules under it.
pub fn library_of_module(module: String) -> Result(String, Nil) {
  let top = string.split(module, "/") |> list.first |> result.unwrap("")
  case list.contains(libraries, top) {
    True -> Ok(top)
    False -> Error(Nil)
  }
}

/// The shared library a source file belongs to, wherever it lives.
pub fn library_of(path: String) -> Result(String, Nil) {
  module_of(path) |> result.try(library_of_module)
}

/// The extension directory that owns the tables a source file's SQL may
/// name: its extension's, or for a shared library the directory
/// `library_tables` names.
pub fn table_owner_of(path: String) -> Result(String, Nil) {
  case extension_of(path) {
    Ok(extension) -> Ok(extension)
    Error(Nil) ->
      library_of(path) |> result.try(list.key_find(library_tables, _))
  }
}

/// Whether `module` is an extension's top module, `albedo_ext_<dir>`, which
/// exports the directory's constructors to the registry.
pub fn is_extension_top(module: String) -> Bool {
  string.starts_with(module, extension_package) && !string.contains(module, "/")
}

/// Whether `path` is the source of an SDK module, wherever it lives.
pub fn is_sdk(path: String) -> Bool {
  case module_of(path) {
    Ok(module) -> is_sdk_module(module)
    Error(Nil) -> False
  }
}

/// Whether `module` is one of the SDK's: `albedo_sdk` or a module under it.
pub fn is_sdk_module(module: String) -> Bool {
  within(module, sdk) || within(module, sdk <> "/")
}

/// Whether `path` is the extension registry's source, wherever it lives.
pub fn is_registry(path: String) -> Bool {
  module_of(path) == Ok(registry)
}

/// Whether `module` is under the module path prefix `prefix`, such as
/// `albedo_sdk/`, or is the module `prefix` names when it has no
/// trailing slash.
pub fn within(module: String, prefix: String) -> Bool {
  case string.ends_with(prefix, "/") {
    True -> string.starts_with(module, prefix)
    False -> module == prefix
  }
}
